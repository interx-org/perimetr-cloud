# Windows PowerShell 5.1. Inspect raw SIDs and ACEs without translated names,
# Get-Acl formatting, profiles or filesystem-provider wildcard expansion.
$ErrorActionPreference = 'Stop'

function Assert-PrivateAcl($path, $directory) {
    $attributes = [IO.File]::GetAttributes($path)
    if ($attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
        $attributes.HasFlag([IO.FileAttributes]::Directory) -ne $directory) { throw 'type' }

    if ($directory) {
        $acl = [IO.Directory]::GetAccessControl($path)
        # Protected root, inheritable by both files and directories.
        $flags = [Security.AccessControl.AceFlags]'ObjectInherit, ContainerInherit'
    } else {
        $acl = [IO.File]::GetAccessControl($path)
        $flags = [Security.AccessControl.AceFlags]::Inherited
    }

    $raw = [Security.AccessControl.RawSecurityDescriptor]::new($acl.GetSecurityDescriptorBinaryForm(), 0)
    if ($acl.AreAccessRulesProtected -ne $directory -or
        $raw.Owner.Value -notin $owners -or $null -eq $raw.DiscretionaryAcl) { throw 'acl' }

    $userAccess = $false
    foreach ($ace in $raw.DiscretionaryAcl) {
        if ($ace.AceType -ne [Security.AccessControl.AceType]::AccessAllowed -or
            $ace.AceFlags -ne $flags -or $ace.SecurityIdentifier.Value -notin $allowed) { throw 'ace' }
        if ($ace.SecurityIdentifier.Value -eq $user -and ($ace.AccessMask -band 1)) { $userAccess = $true }
    }
    if (!$userAccess) { throw 'no user access' }
}

try {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if (!$user -or $user -eq 'S-1-5-18') { throw 'user' }
    $allowed = @($user, 'S-1-5-18')
    # An elevated administrator creates files in the name of the group.
    $owners = $allowed + 'S-1-5-32-544'
    $dir = $env:BASE_ACL_DIRECTORY
    if (![string]::Equals([IO.Path]::GetFullPath($dir), $dir, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'path'
    }
    $root = [IO.Path]::GetPathRoot($dir)
    $drive = [IO.DriveInfo]::new($root)
    if ($drive.DriveType -ne [IO.DriveType]::Fixed -or $drive.DriveFormat -ne 'NTFS') { throw 'drive' }

    $current = $root
    foreach ($component in $dir.Substring($root.Length).Split('\')) {
        $current = [IO.Path]::Combine($current, $component)
        if ([IO.File]::GetAttributes($current).HasFlag([IO.FileAttributes]::ReparsePoint)) { throw 'link' }
    }
    Assert-PrivateAcl $dir $true
    foreach ($file in @('setup.code', 'RESTORE')) {
        $path = [IO.Path]::Combine($dir, $file)
        try {
            [void][IO.File]::GetAttributes($path)
        } catch [IO.FileNotFoundException] {
            if ($file -eq 'setup.code' -and $env:BASE_ACL_PHASE -eq 'read') { throw }
            continue
        }
        Assert-PrivateAcl $path $false
    }
    [Console]::Write('OK')
} catch {
    exit 1
}
