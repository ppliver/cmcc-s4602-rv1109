#!/usr/bin/env python3
"""Rescue s4602 from kg-patch crash loop: hammer SSH during the pre-crash
window (dropbear ~2s .. swapp oops ~6.2s, reboot ~13.5s), fix kg=1, push
fail-safe scripts, reboot. Fallback: ask user for SD swap."""
import sys, time, pathlib
import paramiko

HOST = "192.168.6.214"
FIX = "sed -i 's/^kg=0/kg=1/' /data/www/modules.conf && grep -c '^kg=1' /data/www/modules.conf && /sbin/reboot"

def push(c, name):
    data = pathlib.Path(f"upgrade/s4602_upgrade/base/{name}").read_bytes()
    assert b"\r\n" not in data, name
    chan = c.get_transport().open_session()
    chan.exec_command(f"cat > /data/www/{name}")
    chan.sendall(data)
    chan.shutdown_write()
    rc = chan.recv_exit_status()
    return rc

def main():
    deadline = time.time() + 300
    attempt = 0
    while time.time() < deadline:
        attempt += 1
        try:
            c = paramiko.SSHClient()
            c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
            c.connect(HOST, 22, "root", "admin888", timeout=3, banner_timeout=3,
                      auth_timeout=3, look_for_keys=False, allow_agent=False)
            print(f"[{attempt}] SSH connected at {time.strftime('%H:%M:%S')} — fixing")
            # 1) config fix first (smallest, fastest)
            _, out, _ = c.exec_command(FIX, timeout=10)
            print("    conf fix:", out.read().decode(errors="replace").strip())
            # 2) push fail-safe scripts (best effort)
            for n in ("bootfix.sh", "swapp_ctl.sh"):
                try:
                    print(f"    push {n}: rc={push(c, n)}")
                except Exception as e:
                    print(f"    push {n} failed: {e}")
            c.close()
            print("RESCUE DONE — device rebooting into stable config")
            return 0
        except Exception as e:
            print(f"[{attempt}] {type(e).__name__} {str(e)[:60]}")
            time.sleep(1.2)
    print("RESCUE FAILED after", attempt, "attempts — need SD card swap")
    return 1

if __name__ == "__main__":
    sys.exit(main())
