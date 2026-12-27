import socket, unittest
import cloud
import private_pg as pg


class Port(unittest.TestCase):
    def busy(self):
        s = socket.socket(); self.addCleanup(s.close); s.bind(('127.0.0.1', 0)); s.listen(1)
        return s.getsockname()[1]

    def test_permanent_address_never_moves_to_another_port(self):
        with self.assertRaises(pg.Refused): cloud.choose_port(dict(port=self.busy(), fixed=True), '127.0.0.1', 0)

    def test_evaluation_without_a_chosen_port_still_finds_a_free_one(self):
        port = self.busy()
        self.assertNotEqual(cloud.choose_port(dict(port=port), '127.0.0.1', 0), port)

    def test_reserved_and_privileged_ports_are_refused(self):
        for port in (80, 5432, 47631, 70000):
            with self.subTest(port), self.assertRaises(pg.Refused): cloud.check_port(port)
        self.assertEqual(cloud.check_port(8443), 8443)

    def test_editor_address_is_permanent_too(self):
        # Employee computers store both ports in the connection profile.
        self.assertEqual(cloud.office_port(dict(port=8443, fixed=True)), 8444)
        self.assertEqual(cloud.office_port(dict(port=8443)), 0)

    def test_port_whose_neighbour_is_unusable_is_refused(self):
        for port in (5431, 47630, 65535):
            with self.subTest(port), self.assertRaises(pg.Refused): cloud.check_port(port)


if __name__ == '__main__': unittest.main()
