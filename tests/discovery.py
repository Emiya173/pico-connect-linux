"""DNS-SD interoperability on the isolated pico0 interface created by test-discovery."""
import ctypes as ct
import ipaddress
import os
import socket
import struct
import sys
import threading
import time

import dns.flags
import dns.message
import dns.name
import dns.rdata
import dns.rdatatype
import dns.rrset


LAN = "10.42.0.1"
GROUP = ("224.0.0.251", 5353)
PICO = "_picoxrss2._tcp.local."
OSC = "_oscjson._tcp.local."


def announce(sock, service, instance, host, port, ttl=120):
    name = f"{instance}.{service}"
    packet = dns.message.Message(id=0)
    packet.flags = dns.flags.QR | dns.flags.AA
    for owner, kind, value in (
        (service, "PTR", name), (name, "SRV", f"0 0 {port} {host}"),
        (name, "TXT", '""'), (host, "A", LAN),
    ):
        packet.answer.append(dns.rrset.from_text(owner, ttl, "IN", kind, value))
    sock.sendto(packet.to_wire(), GROUP)


def records(packet):
    _, flags, questions, answers, authority, additional = struct.unpack_from("!6H", packet)
    if not flags & dns.flags.QR:
        return
    offset = 12
    for _ in range(questions):
        _, size = dns.name.from_wire(packet, offset)
        offset += size + 4
    for _ in range(answers + authority + additional):
        name, size = dns.name.from_wire(packet, offset)
        offset += size
        kind, clas, _, size = struct.unpack_from("!HHIH", packet, offset)
        offset += 10
        # The mDNS cache-flush bit is separate from the DNS record class.
        yield name.to_text(), dns.rdata.from_wire(clas & 0x7fff, kind, packet, offset, size)
        offset += size


def check(library):
    callback = ct.CFUNCTYPE(None, ct.c_void_p, ct.c_void_p, ct.c_size_t, ct.c_uint32, ct.c_uint16)
    run = ct.CDLL(library).pico_mdns
    run.argtypes = [ct.c_char_p, ct.c_char_p, ct.c_uint16, ct.c_bool, ct.c_int, ct.c_void_p, callback]
    run.restype = ct.c_bool
    seen = set()

    @callback
    def resolved(_ctx, name, size, address, port):
        seen.add((ct.string_at(name, size).decode(), str(ipaddress.IPv4Address(address)), port))

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("", GROUP[1]))
        interface = socket.inet_aton(LAN)
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton(GROUP[0]) + interface)
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, interface)
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 255)
        sock.settimeout(0.2)
        stop = os.eventfd(0)
        threads = []
        try:
            for instance, host, port, osc in (
                (b"xre_test", b"pico-test", 56137, False),
                (b"PICO-Connect-VRCFT", b"pico-vrcft-8123", 8123, True),
            ):
                th = threading.Thread(target=run, args=(instance, host, port, osc, stop, 1, resolved), daemon=True)
                th.start()
                threads.append(th)

            advertised = set()
            expected = {("xre_test." + PICO, "pico-test.local.", 56137),
                        ("PICO-Connect-VRCFT." + OSC, "pico-vrcft-8123.local.", 8123),
                        ("pico-test.local.", LAN), ("pico-vrcft-8123.local.", "127.0.0.1")}
            next_advert = 0
            deadline = time.monotonic() + 16
            while time.monotonic() < deadline:
                if time.monotonic() >= next_advert:
                    announce(sock, PICO, "xre_other", "pc.local.", 57122)
                    announce(sock, PICO, "HMD-4", "hmd.local.", 57123)
                    announce(sock, OSC, "VRChat-Client-42", "vrchat.local.", 9001)
                    next_advert = time.monotonic() + 1
                try:
                    for name, data in records(sock.recv(65535)):
                        if data.rdtype == dns.rdatatype.SRV:
                            advertised.add((name, data.target.to_text(), data.port))
                        elif data.rdtype == dns.rdatatype.A:
                            advertised.add((name, data.address))
                except TimeoutError:
                    pass
                if expected <= advertised and {("HMD-4", LAN, 57123), ("VRChat-Client-42", LAN, 9001)} <= seen:
                    break
            else:
                raise AssertionError((expected - advertised, seen))
            assert ("pico-vrcft-8123.local.", LAN) not in advertised
            assert all(not name.startswith("xre_") for name, _, _ in seen)
            announce(sock, OSC, "VRChat-Client-42", "vrchat.local.", 9001, ttl=0)
            deadline = time.monotonic() + 4
            while ("VRChat-Client-42", "0.0.0.0", 0) not in seen:
                assert time.monotonic() < deadline, "missing service removal"
                time.sleep(0.05)
        finally:
            os.eventfd_write(stop, 1)
            for th in threads:
                th.join(3)
            os.close(stop)
        assert all(not th.is_alive() for th in threads)


if __name__ == "__main__":
    check(sys.argv[1])
