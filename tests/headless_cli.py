"""Exercise a built CLI with a loopback headset and independent wire fixtures."""
from contextlib import ExitStack
import json
import mmap
import os
from pathlib import Path
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time


def frame(stream):
    header = stream.read(5)
    if len(header) != 5:
        raise EOFError("host closed the connection")
    channel, size = struct.unpack(">BI", header)
    assert size <= 32 * 1024 * 1024
    body = stream.read(size)
    assert len(body) == size
    return channel, body


def varint(value):
    out = bytearray()
    while value >= 128:
        out.append(128 | (value & 127))
        value >>= 7
    out.append(value)
    return bytes(out)


def field(number, value):
    if isinstance(value, int):
        return varint(number << 3) + varint(value)
    return varint(number << 3 | 2) + varint(len(value)) + value


def send_frame(conn, channel, payload):
    conn.sendall(struct.pack(">BI", channel, len(payload)) + payload)


def fields(data):
    # The session and event envelopes contain only varints and length-delimited fields.
    i = 0
    def integer():
        nonlocal i
        value = 0
        for shift in range(0, 70, 7):
            n = data[i]
            i += 1
            value |= (n & 127) << shift
            if n < 128:
                return value
        raise ValueError("invalid fixture varint")
    while i < len(data):
        tag = integer()
        value = integer()
        if tag & 7 == 2:
            assert i + value <= len(data)
            value, i = data[i:i + value], i + value
        else:
            assert tag & 7 == 0
        yield tag >> 3, value


def confirm_streams(conn, packet):
    offer = dict(fields(dict(fields(packet))[3]))
    streams = list(fields(offer[202]))
    session = field(1, dict(streams)[1])
    video_channel = 41
    for tag, desc in streams:
        if tag == 5:
            stream_id = dict(fields(desc))[1]
            remote = field(4, 2) + field(5, video_channel)
            session += field(5, field(1, stream_id) + field(4, remote))
            video_channel += 1
    ack = field(101, offer[101]) + field(201, offer[201]) + field(202, session)
    send_frame(conn, 1, field(2, b"SetStreamingSessionParamResponse") + field(3, ack))


def video_body(packet, mode):
    if mode == "raw":
        return packet
    if mode == "dynamic":
        assert len(packet) > 60
        assert struct.unpack_from("<2f", packet, 32) == (0.5, 0.5)
        assert struct.unpack_from(">q", packet, 40)[0] > 0
        return packet[60:]
    assert mode == "dynamic-extension" and packet[4] == 2
    offset = 5
    for expected_tag, expected_length in [(2, 24), (3, 16)]:
        tag, length = struct.unpack_from(">HI", packet, offset)
        assert (tag, length) == (expected_tag, expected_length)
        offset += 6 + length
    assert len(packet) > offset
    return packet[offset:]


def complete_handshake(conn, stream, request):
    # The outbound ConnectPeerServiceReq is the host's first request. Complete
    # discovery so this legacy headset can start a synthetic desktop stream.
    assert request.startswith(bytes.fromhex("30 08 65 10 01"))
    device = field(1, b"test-id") + field(2, b"Loopback HMD") + field(3, b"Android")
    response = field(1, 1) + field(3, field(2, device))
    send_frame(conn, 0, b"\x40" + response)
    channel, allocation = frame(stream)
    assert channel == 0 and b"AllocateSwitchChannelEvent" in allocation


def check_synthetic_video(conn, stream, codec, mode):
    # The first local switch channel allocated by a fresh host is channel 1.
    resolution = b"\x0d" + struct.pack("<f", 640) + b"\x15" + struct.pack("<f", 480)
    params = field(101, b"1") + field(201, resolution) + field(202, 30)
    event = field(2, b"StartDisplayStreamingRequest") + field(3, field(101, b"test") + field(102, params))
    send_frame(conn, 1, event)

    received = bytearray()
    negotiated = False
    acknowledged = False
    focus_reset = False
    deadline = time.monotonic() + 15
    frames = 0
    while frames < 18 or not (negotiated and acknowledged and focus_reset):
        conn.settimeout(max(0.1, deadline - time.monotonic()))
        if time.monotonic() >= deadline:
            raise TimeoutError("synthetic desktop produced no decodable video")
        channel, payload = frame(stream)
        if channel == 1 and b"SetStreamingSessionParamRequest" in payload:
            confirm_streams(conn, payload)
            negotiated = True
        if channel == 1 and b"StartDisplayStreamingResponse" in payload:
            body = dict(fields(dict(fields(payload))[3]))
            assert body[101] == b"test" and dict(fields(body[201]))[101] == b"1"
            acknowledged = True
            # A headset can enter PREPARE while the pointer is still on the host.
            send_frame(conn, 1, field(2, b"PCHActiveEvent") + field(3, field(1, 1)))
        if channel == 1 and b"PCHRequestEvent" in payload:
            focus_reset = True
        if channel == 41:
            received.extend(video_body(payload, mode))
            frames += 1
            if frames == 3:
                # Ask the running encoder for an IDR, well before the 30-frame GOP.
                send_frame(conn, 2, b"\xbd\x01")
    demuxer = {"h264": "h264", "h265": "hevc", "av1": "obu"}[codec]
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-f", demuxer, "-show_packets", "-show_entries",
         "packet=flags", "-of", "json", "pipe:0"],
        input=received, capture_output=True, check=True, timeout=10,
    )
    packets = json.loads(probe.stdout)["packets"]
    assert any("K" in p["flags"] for p in packets[3:18]), "no keyframe after headset feedback"
    decoded = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", demuxer, "-i", "pipe:0", "-frames:v", "1",
         "-pix_fmt", "gray", "-f", "rawvideo", "pipe:1"],
        input=received, capture_output=True, check=True, timeout=10,
    )
    assert len(decoded.stdout) == 640 * 480 and min(decoded.stdout) < max(decoded.stdout)


def driver_keyframe():
    return subprocess.run([
        "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=red:s=640x384",
        "-frames:v", "1", "-c:v", "libx264", "-f", "h264", "pipe:1",
    ], capture_output=True, check=True, timeout=10).stdout


def connect_encoded_driver(home, payload, index):
    path = str(Path(home) / ".local/share/pico-connect-linux/vr-encoded.sock")
    sock = socket.socket(socket.AF_UNIX)
    deadline = time.monotonic() + 3
    while True:
        try:
            sock.connect(path)
            break
        except (FileNotFoundError, ConnectionRefusedError):
            if time.monotonic() >= deadline:
                sock.close()
                raise
            time.sleep(.01)
    for eye in (0, 1):
        header = struct.pack("<8I9fI4q", 0x50454e43, eye, index, 1, 640, 384,
                             len(payload), 1, 0, 0, 0, 1, 0, 0, 0,
                             (.375, .625)[eye], .5, 0, 1001, 1002, 1, 2)
        sock.sendall(header[:17])
        sock.sendall(header[17:] + payload)
    return sock


def check_stereo(conn, stream, home, codec, reconnect=False):
    # Real driver ABI, two different eye images, padded BGRA rows and known gaze.
    path = Path(home) / ".local/share/pico-connect-linux/vr-frames.shm"
    path.parent.mkdir(parents=True, exist_ok=True)
    idr = driver_keyframe() if reconnect else None
    direct_socket = None
    direct_index = 4242
    direct_seen = set()
    stop = threading.Event()
    with path.open("w+b") as file:
        file.truncate(128 + 256 * 1024 * 1024)
        with mmap.mmap(file.fileno(), 128 + 4 * 40) as slot:
            for row in range(4):
                at = 128 + row * 40
                slot[at:at+32] = bytes([40, 40, 40, 255]) * 4 + bytes([180, 180, 180, 255]) * 4
            struct.pack_into("<IIQIIIIq4f", slot, 0, 0x50564B46, 1, 2, 8, 4, 40, 2, 23000, .25, .5, .75, .5)

            def present():
                seq = 2
                while not stop.wait(1 / 30):
                    struct.pack_into("<Q", slot, 8, seq + 1)
                    struct.pack_into("<q", slot, 32, 23000 + seq)
                    seq += 2
                    struct.pack_into("<Q", slot, 8, seq)

            producer = threading.Thread(target=present)
            producer.start()
            try:
                send_frame(conn, 1, field(2, b"StartSteamVRStreamingRequest") + field(3, field(101, b"test-vr")))
                deadline = time.monotonic() + 15
                eyes = {0.25: {}, 0.75: {}}
                channels = {}
                while any(len(eye) < 8 for eye in eyes.values()):
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise TimeoutError("missing stereo eye frames")
                    conn.settimeout(remaining)
                    channel, packet = frame(stream)
                    if channel == 1 and b"SetStreamingSessionParamRequest" in packet:
                        confirm_streams(conn, packet)
                        if reconnect:
                            direct_socket = connect_encoded_driver(home, idr, direct_index)
                    if channel not in (41, 42) or len(packet) <= 60:
                        continue
                    gaze, y = struct.unpack_from("<2f", packet, 32)
                    if direct_socket is not None:
                        if struct.unpack_from(">I", packet)[0] == direct_index:
                            assert gaze == {41: .375, 42: .625}[channel] and packet[60:] == idr
                            direct_seen.add(channel)
                            if len(direct_seen) == 2:
                                direct_socket.close()
                                direct_socket = None
                        continue
                    if gaze not in eyes or y != .5:
                        continue
                    channels.setdefault(gaze, channel)
                    assert channels[gaze] == channel
                    index = struct.unpack_from(">I", packet)[0]
                    eyes[gaze][index] = packet[60:]
                    if reconnect and direct_index == 4242 and min(map(len, eyes.values())) >= 4:
                        direct_index += 1
                        direct_seen.clear()
                        eyes = {.25: {}, .75: {}}
                        direct_socket = connect_encoded_driver(home, idr, direct_index)
                if reconnect:
                    assert direct_index == 4243 and len(direct_seen) == 2
                    print("Received both driver IDR pairs and resumed shared-memory stereo after each disconnect")
                assert len(set(channels.values())) == 2
                assert len(set(eyes[.25]) & set(eyes[.75])) >= 4
            finally:
                if direct_socket is not None:
                    direct_socket.close()
                stop.set()
                producer.join()
    demuxer = {"h264": "h264", "h265": "hevc", "av1": "obu"}[codec]
    for gaze, expected in [(.25, 40), (.75, 180)]:
        decoded = subprocess.run(
            ["ffmpeg", "-v", "error", "-f", demuxer, "-i", "pipe:0", "-frames:v", "1",
             "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"],
            input=b"".join(eyes[gaze].values()), capture_output=True, check=True, timeout=10,
        ).stdout
        assert len(decoded) == 640 * 384 * 3, len(decoded)
        assert abs(decoded[len(decoded)//2] - expected) <= 7, (gaze, decoded[len(decoded)//2])


def check(binary, home, codec, mode, stereo=False, fallback=False, reconnect=False, tcp_reconnect=False):
    env = dict(os.environ, HOME=home, XDG_RUNTIME_DIR=home, XDG_DATA_HOME=home)
    if fallback:
        env.update(GST_PLUGIN_PATH_1_0="", GST_PLUGIN_SYSTEM_PATH_1_0="",
                   GST_REGISTRY_1_0=str(Path(home) / "empty-gst-registry"))
    for name in ("WAYLAND_DISPLAY", "DISPLAY", "DBUS_SESSION_BUS_ADDRESS"):
        env.pop(name, None)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(10)
        peer = f"127.0.0.1:{listener.getsockname()[1]}"
        child = subprocess.Popen(
            [binary, "--port", "0", "--name", "headless-smoke", "--connect", peer,
             "--capture", os.getenv("PICO_TEST_CAPTURE", "test"), "--codec", codec, "--package", mode,
             "--vr-source", "steamvr", "--vr-width", "1280", "--vr-height", "768", "--vr-fps", "72",
             "--encoder", "nvenc" if reconnect else os.getenv("PICO_TEST_ENCODER", "software"), "--no-pch", "--no-usb", "--no-osc"],
            env=env,
        )
        try:
            with ExitStack() as sockets:
                conn = sockets.enter_context(listener.accept()[0])
                stream = sockets.enter_context(conn.makefile("rb"))
                conn.settimeout(5)
                channel, hello = frame(stream)
                assert channel == 254 and hello[:4] == b"PRC1" and len(hello) == 12
                channel, request = frame(stream)
                assert channel == 0 and request.startswith(bytes.fromhex("30 08 65"))
                assert b"headless-smoke" in request

                # KeepAliveReq id 47, timestamp 123. Then ClockSyncReq id 48,
                # sequence 4, t1=100. These exercise the packaged receive/reply path.
                for req, prefix in (
                    ("30 08 b9 17 10 2f 1a 02 08 7b", "40 08 2f"),
                    ("30 08 ba 17 10 30 1a 04 08 04 10 64", "40 08 30"),
                ):
                    payload = bytes.fromhex(req)
                    conn.sendall(struct.pack(">BI", 0, len(payload)) + payload)
                    channel, reply = frame(stream)
                    assert channel == 0 and reply.startswith(bytes.fromhex(prefix))
                    assert payload[-2:] in reply

                if tcp_reconnect:
                    # Lose the old socket partway through a frame. The new
                    # decoder starts at a header, preserving the first RPC.
                    conn.sendall(struct.pack(">BI", 0, 100) + b"partial")
                    sockets.close()
                    conn = sockets.enter_context(listener.accept()[0])
                    conn.settimeout(5)
                    stream = sockets.enter_context(conn.makefile("rb"))
                    assert frame(stream) == (254, hello)
                complete_handshake(conn, stream, request)
                if stereo:
                    check_stereo(conn, stream, home, codec, reconnect)
                else:
                    check_synthetic_video(conn, stream, codec, mode)
                child.send_signal(signal.SIGTERM)
                assert child.wait(timeout=10) == 0
                assert not list(Path(home).rglob("*.sock"))
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()


if __name__ == "__main__":
    codec = os.environ.get("PICO_TEST_CODEC", "h264")
    mode = os.environ.get("PICO_TEST_PACKAGE", "dynamic-extension")
    reconnect = "--driver-reconnect" in sys.argv[2:]
    stereo = reconnect or "--stereo" in sys.argv[2:]
    if reconnect:
        codec = "h264"
    if stereo:
        mode = "dynamic"
    with tempfile.TemporaryDirectory(prefix="pico-cli-") as directory:
        check(sys.argv[1], directory, codec, mode, stereo, "--ffmpeg" in sys.argv[2:], reconnect,
              "--tcp-reconnect" in sys.argv[2:])
    kind = "stereo" if stereo else "desktop"
    print(f"Headless CLI passed PRC1, keepalive, clock sync, decoded {codec} ({mode}, {kind}) and SIGTERM shutdown")
