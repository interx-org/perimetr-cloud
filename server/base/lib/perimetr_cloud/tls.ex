defmodule PerimetrCloud.TLS do
  @moduledoc """
  The installation's own certificate authority and the server certificate.

  Employee computers trust `ca.crt` once. The server certificate is renewed at a
  start in the second half of its life, always under the same authority.
  """
  require Record
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.Files

  # Apple refuses server certificates over 825 days.
  @days 800
  @ca_days 3650

  @include "public_key/include/public_key.hrl"
  for {name, tag} <- [
        tbs: :OTPTBSCertificate,
        cert: :OTPCertificate,
        validity: :Validity,
        extension: :Extension,
        basic: :BasicConstraints,
        authority: :AuthorityKeyIdentifier,
        name: :AttributeTypeAndValue,
        spki: :OTPSubjectPublicKeyInfo,
        algorithm: :PublicKeyAlgorithm,
        signature: :SignatureAlgorithm,
        private: :RSAPrivateKey,
        public: :RSAPublicKey
      ] do
    Record.defrecordp(name, tag, Record.extract(tag, from_lib: @include))
  end

  @rsa {1, 2, 840, 113_549, 1, 1, 1}
  @sha256_rsa {1, 2, 840, 113_549, 1, 1, 11}
  @common_name {2, 5, 4, 3}
  @subject_key {2, 5, 29, 14}
  @key_usage {2, 5, 29, 15}
  @alt_name {2, 5, 29, 17}
  @basic {2, 5, 29, 19}
  @authority_key {2, 5, 29, 35}
  @extended {2, 5, 29, 37}
  @server_auth {1, 3, 6, 1, 5, 5, 7, 3, 1}

  def create!(dir, host, opts \\ []) do
    key = :public_key.generate_key({:rsa, 3072, 65_537})

    subject =
      {:rdnSequence,
       [[name(type: @common_name, value: {:utf8String, "Perimetr Cloud CA " <> host})]]}

    extensions = [
      extension(extnID: @basic, critical: true, extnValue: basic(cA: true, pathLenConstraint: 0)),
      extension(extnID: @key_usage, critical: true, extnValue: [:keyCertSign, :cRLSign]),
      extension(extnID: @subject_key, critical: false, extnValue: key_id(key)),
      extension(
        extnID: @authority_key,
        critical: false,
        extnValue: authority(keyIdentifier: key_id(key))
      )
    ]

    ca = certificate(key, key, subject, subject, @ca_days, extensions)
    write!(dir, "ca.key", key_pem(key))
    write!(dir, "ca.crt", cert_pem(ca))
    issue!(dir, host, opts[:days] || @days)
  end

  @doc "Returns true when a new server certificate was written."
  def renew!(dir, host, opts \\ []) do
    if opts[:force] || not good?(dir, host) do
      issue!(dir, host, @days)
      true
    else
      false
    end
  end

  @doc "SHA-256 of the authority, to compare on another computer."
  def fingerprint(dir), do: dir |> ca_der!() |> Files.sha256() |> String.upcase()

  defp issue!(dir, host, days) do
    {:ok, ip} = :inet.parse_ipv4strict_address(to_charlist(host))
    ca_key = key!(dir, "ca.key")
    cert(tbsCertificate: ca) = :public_key.pkix_decode_cert(ca_der!(dir), :otp)
    need!(public_of(ca_key) == cert_key(ca), "ca.key does not belong to ca.crt")

    key = :public_key.generate_key({:rsa, 2048, 65_537})
    subject = {:rdnSequence, [[name(type: @common_name, value: {:utf8String, host})]]}

    extensions = [
      extension(extnID: @basic, critical: true, extnValue: basic(cA: false)),
      extension(
        extnID: @key_usage,
        critical: true,
        extnValue: [:digitalSignature, :keyEncipherment]
      ),
      extension(extnID: @extended, critical: false, extnValue: [@server_auth]),
      extension(
        extnID: @alt_name,
        critical: false,
        extnValue: [iPAddress: ip |> Tuple.to_list() |> :binary.list_to_bin()]
      ),
      extension(extnID: @subject_key, critical: false, extnValue: key_id(key)),
      extension(
        extnID: @authority_key,
        critical: false,
        extnValue: authority(keyIdentifier: key_id(ca_key))
      )
    ]

    # The issuer is copied from the authority, so both names are equal byte by byte.
    leaf = certificate(key, ca_key, tbs(ca, :subject), subject, days, extensions)
    # A cut between the two files is found by good?/2 at the next start.
    write!(dir, "server.key", key_pem(key))
    write!(dir, "server.crt", cert_pem(leaf))
    :ok
  end

  defp good?(dir, host) do
    with {:ok, ip} <- :inet.parse_ipv4strict_address(to_charlist(host)),
         [{:Certificate, der, _}] <- pem(dir, "server.crt"),
         [_ | _] <- pem(dir, "server.key"),
         cert(tbsCertificate: leaf) <- :public_key.pkix_decode_cert(der, :otp),
         true <- public_of(key!(dir, "server.key")) == cert_key(leaf),
         true <- :public_key.pkix_is_issuer(der, ca_der!(dir)),
         true <- :public_key.pkix_verify(der, cert_key(ca_tbs(dir))),
         true <- :public_key.pkix_verify_hostname(der, ip: ip) do
      validity(notAfter: until) = tbs(leaf, :validity)
      DateTime.diff(time(until), DateTime.utc_now(), :day) >= div(@days, 2)
    else
      _ -> false
    end
  end

  defp certificate(key, signer, issuer, subject, days, extensions) do
    now = DateTime.utc_now()

    tbs(
      version: :v3,
      serialNumber: :binary.decode_unsigned(<<1, :crypto.strong_rand_bytes(15)::binary>>),
      signature: signature(algorithm: @sha256_rsa, parameters: {:asn1_OPENTYPE, <<5, 0>>}),
      issuer: issuer,
      # Employee computers may run a little behind the server.
      validity:
        validity(
          notBefore: stamp(DateTime.add(now, -300)),
          notAfter: stamp(DateTime.add(now, days, :day))
        ),
      subject: subject,
      subjectPublicKeyInfo:
        spki(
          algorithm: algorithm(algorithm: @rsa, parameters: :NULL),
          subjectPublicKey: public_of(key)
        ),
      extensions: extensions
    )
    |> :public_key.pkix_sign(signer)
  end

  defp stamp(%{year: year} = time) when year < 2050,
    do: {:utcTime, time |> Calendar.strftime("%y%m%d%H%M%SZ") |> to_charlist()}

  defp stamp(time),
    do: {:generalTime, time |> Calendar.strftime("%Y%m%d%H%M%SZ") |> to_charlist()}

  defp time({:utcTime, text}), do: time({:generalTime, ~c"20" ++ text})

  defp time({:generalTime, text}) do
    <<y::binary-4, m::binary-2, d::binary-2, h::binary-2, i::binary-2, s::binary-2, "Z">> =
      to_string(text)

    {:ok, time, 0} = DateTime.from_iso8601("#{y}-#{m}-#{d}T#{h}:#{i}:#{s}Z")
    time
  end

  defp public_of(private(modulus: n, publicExponent: e)),
    do: public(modulus: n, publicExponent: e)

  defp cert_key(tbs) do
    spki(subjectPublicKey: key) = tbs(tbs, :subjectPublicKeyInfo)
    key
  end

  defp key_id(key), do: :crypto.hash(:sha, :public_key.der_encode(:RSAPublicKey, public_of(key)))

  defp ca_tbs(dir) do
    cert(tbsCertificate: tbs) = :public_key.pkix_decode_cert(ca_der!(dir), :otp)
    tbs
  end

  defp ca_der!(dir) do
    [{:Certificate, der, _}] = pem(dir, "ca.crt")
    der
  end

  defp key!(dir, name) do
    [entry] = pem(dir, name)
    :public_key.pem_entry_decode(entry)
  end

  defp pem(dir, name),
    do: dir |> Path.join(name) |> Files.read!(65_536) |> :public_key.pem_decode()

  defp key_pem(key),
    do: :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])

  defp cert_pem(der), do: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
  defp write!(dir, name, data), do: Files.atomic!(Path.join(dir, name), data)
end
