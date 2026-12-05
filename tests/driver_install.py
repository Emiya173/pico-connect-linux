"""Exercise OpenVR registration via the CLI in a temporary home directory."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def check(binary, home):
    data = home / ".local/share/pico-connect-linux"
    driver = data / "driver"
    registry = home / ".config/openvr/openvrpaths.vrpath"
    backup = registry.with_suffix(".vrpath.pico-backup")
    layer = data / "libpico_vulkan_layer.so"
    manifest = home / ".local/share/vulkan/implicit_layer.d/VkLayer_pico_connect.json"
    # Use the installed layer itself as the source on reinstall.
    data.mkdir(parents=True)
    (data / "driver_pico_linux.so").write_bytes(b"test driver\n")
    layer.write_bytes(b"test layer\n")
    env = dict(os.environ, HOME=str(home), PICO_CONNECT_DRIVER_DIR=str(data))
    registry.parent.mkdir(parents=True)
    original = {"external_drivers": ["/other"], "runtime": ["/existing"], "unknown": 12}
    raw = json.dumps(original).encode()
    registry.write_bytes(raw)

    def run(*args, success=True):
        cmd = subprocess.run([binary, *args], env=env, capture_output=True, timeout=10)
        assert (cmd.returncode == 0) == success, (cmd.stdout, cmd.stderr)
        return cmd.stdout

    opts = ["--install-steamvr", "--with-vk-layer", "--dpvr", "--dpvr-clarity=2"]
    with ThreadPoolExecutor(max_workers=3) as pool:
        assert all(b"Registered: true" in out for out in pool.map(lambda _: run(*opts), range(3)))
    assert json.loads(registry.read_bytes()) == dict(original, external_drivers=["/other", str(driver)])
    assert backup.read_bytes() == raw
    assert (driver / "bin/linux64/driver_pico_linux.so").stat().st_size > 0
    assert layer.stat().st_size > 0
    assert json.loads(manifest.read_bytes())["layer"]["library_path"] == str(layer)
    assert (data / "driver-config.txt").read_text() == "width=4200\nheight=3882\nfps=90\ndp_mode=2\ndp_rotation=0\n"
    profiles = sorted((driver / "resources/input").glob("*.json"))
    assert len(profiles) == 4 and all(json.loads(p.read_bytes()) for p in profiles)
    assert json.loads((driver / "driver.vrdrivermanifest").read_bytes())["name"] == "pico_linux"
    assert json.loads((driver / "resources/settings/default.vrsettings").read_bytes())["driver_pico_linux"]["enable"]

    run("--unregister-steamvr")
    run("--unregister-steamvr")
    assert json.loads(registry.read_bytes()) == original and not manifest.exists()
    registry.write_text('{"external_drivers":true}')
    config = data / "driver-config.txt"
    previous_config = config.read_bytes()
    run("--install-steamvr", "--vr-width=1024", success=False)
    assert config.read_bytes() == previous_config
    assert registry.read_text() == '{"external_drivers":true}' and backup.read_bytes() == raw
    registry.unlink()
    run("--install-steamvr")
    default = json.loads(registry.read_bytes())
    assert default["external_drivers"] == [str(driver)] and default["jsonid"] == "vrpathreg"
    assert default["runtime"] == [str(home / ".local/share/Steam/steamapps/common/SteamVR")]
    run("--unregister-steamvr")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        check(str(Path(sys.argv[1]).resolve()), Path(directory))
    print("OpenVR CLI install, reinstall, registry preservation and unregister passed")
