#!/usr/bin/env python3
"""elio-backup GTK4 frontend (PyGObject).

Talks to the elio-backup *backend* only through the NDJSON event protocol
(see doc-elio-backup/protocol.md). The frontend runs as the *unprivileged*
user (Wayland-safe); the privileged work is launched via pkexec, resolved by
backend_command().

The widget tree and event handling are built so they can be driven without
running the GTK main loop (headless tests):
    view = BackupView(interactive=False)
    view.on_event({"type": "progress", "pct": 50, "phase": "copy"})
"""
import gi

gi.require_version("Gtk", "4.0")
from gi.repository import Gtk, GLib  # noqa: E402

import json  # noqa: E402
import os  # noqa: E402
import shutil  # noqa: E402
import subprocess  # noqa: E402

APP_ID = "com.github.elio.backup.gui"
NEW_ALERT = hasattr(Gtk, "AlertDialog") and hasattr(Gtk.AlertDialog, "choose")

# Optional desktop notifications (libnotify, Ubuntu: gir1.2-notify-0.7).
try:
    gi.require_version("Notify", "0.7")
    from gi.repository import Notify  # noqa: E402
    Notify.init("elio-backup")
except (ValueError, ImportError):
    Notify = None

PHASE_LABEL = {
    "snapshot": "スナップショット作成中…",
    "copy": "読み出し・圧縮・転送中…",
    "expand": "イメージ展開中…",
    "merge": "増分マージ中…",
    "recompress": "再圧縮・転送中…",
    "finalize": "完了処理中…",
    "restore": "リストア中…",
    "dup": "コピー中…",
    "clone": "クローン中…",
    "export": "ディスクイメージ作成中…",
    "done": "完了",
}


def backend_bin():
    env = os.environ.get("ELIO_BACKUP_BIN")
    if env:
        return env
    if os.path.exists("/usr/bin/elio-backup"):
        return "/usr/bin/elio-backup"
    return shutil.which("elio-backup") or "elio-backup"


def backend_command():
    """Command prefix used to (re)exec the backend, elevating via pkexec."""
    binpath = backend_bin()
    if os.geteuid() != 0 and shutil.which("pkexec"):
        return ["pkexec", binpath]
    return [binpath]


def list_partitions():
    try:
        out = subprocess.run(
            ["lsblk", "-b", "-n", "-l", "-o", "NAME,SIZE,FSTYPE,MOUNTPOINTS,TYPE"],
            capture_output=True, text=True, check=True, timeout=10,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    parts = []
    for line in out.splitlines():
        cols = line.split()
        if len(cols) < 5 or cols[4] != "part":
            continue
        size = cols[1]
        parts.append({
            "dev": "/dev/" + cols[0],
            "size": int(size) if size.isdigit() else 0,
            "fstype": "" if cols[2] in ("", "[none]") else cols[2],
            "mount": "" if cols[3] in ("", "[none]") else cols[3].split(",")[0],
        })
    return parts


def human_size(nbytes):
    if nbytes <= 0:
        return "-"
    val = float(nbytes)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if val < 1024 or unit == "TiB":
            return f"{val:.0f}{unit}" if unit == "B" else f"{val:.1f}{unit}"
        val /= 1024
    return f"{val:.1f}TiB"


class BackupView(Gtk.Box):
    def __init__(self, interactive=True):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        self.interactive = interactive
        self.proc = None
        self.state = "idle"          # idle | running | done | error
        self.last_rc = None
        self.last_error = ""
        self._devices = []
        self._outbuf = b""
        self._errbuf = b""
        self._pulse_src = None

        self.set_margin_top(12)
        self.set_margin_bottom(12)
        self.set_margin_start(12)
        self.set_margin_end(12)
        self._build_ui()
        self.refresh_devices()

    # -- UI -----------------------------------------------------------------
    def _build_ui(self):
        self.append(Gtk.Label(label="バックアップ元のパーティション", xalign=0))

        self.listbox = Gtk.ListBox()
        self.listbox.set_selection_mode(Gtk.SelectionMode.SINGLE)
        scrolled = Gtk.ScrolledWindow()
        scrolled.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scrolled.set_vexpand(True)
        scrolled.set_min_content_height(160)
        scrolled.set_child(self.listbox)
        self.append(scrolled)

        refresh = Gtk.Button(label="一覧を更新")
        refresh.connect("clicked", lambda _b: self.refresh_devices())
        self.append(refresh)

        dest_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        dest_box.append(Gtk.Label(label="保存先ファイル", xalign=0))
        self.dest = Gtk.Entry()
        self.dest.set_hexpand(True)
        self.dest.set_text("/backups/backup.img")
        dest_box.append(self.dest)
        browse = Gtk.Button(label="…")
        browse.connect("clicked", self.on_browse)
        dest_box.append(browse)
        self.append(dest_box)

        self.status = Gtk.Label(label="待機中", xalign=0)
        self.append(self.status)

        self.progressbar = Gtk.ProgressBar()
        self.progressbar.set_show_text(True)
        self.progressbar.set_fraction(0.0)
        self.append(self.progressbar)

        actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        self.start_btn = Gtk.Button(label="バックアップ実行")
        self.start_btn.connect("clicked", self.on_backup)
        self.cancel_btn = Gtk.Button(label="中止")
        self.cancel_btn.set_sensitive(False)
        self.cancel_btn.connect("clicked", self.on_cancel)
        actions.append(self.start_btn)
        actions.append(self.cancel_btn)
        self.append(actions)

    def refresh_devices(self):
        self.listbox.remove_all()
        self._devices = []
        for p in list_partitions():
            label = "{}  ·  {}  ·  {}{}".format(
                p["dev"], human_size(p["size"]), p["fstype"] or "no-fs",
                ("  → " + p["mount"]) if p["mount"] else "",
            )
            row = Gtk.ListBoxRow()
            row.set_child(Gtk.Label(label=label, xalign=0))
            self.listbox.append(row)
            self._devices.append(p["dev"])

    def selected_device(self):
        row = self.listbox.get_selected_row()
        if row is None:
            return None
        idx = row.get_index()
        return self._devices[idx] if 0 <= idx < len(self._devices) else None

    # -- actions ------------------------------------------------------------
    def on_backup(self, _button=None):
        dev = self.selected_device()
        dest = self.dest.get_text().strip()
        if not dev:
            self._dialog_error("パーティションを選択してください")
            return
        if not dest:
            self._dialog_error("保存先ファイルを指定してください")
            return
        argv = backend_command() + [dev, dest, "--yes", "--json"]
        self.start(argv)

    def start(self, argv):
        try:
            self.proc = subprocess.Popen(
                argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0,
            )
        except (OSError, ValueError) as exc:
            self.state = "error"
            self.last_error = str(exc)
            self.last_rc = 127
            self._set_status("起動に失敗しました: " + str(exc))
            return False
        self.state = "running"
        self.last_rc = None
        self.last_error = ""
        self._outbuf = b""
        self._errbuf = b""
        self.set_running(True)
        self._set_status("開始…")
        self._start_pulsing()
        GLib.io_add_watch(self.proc.stdout.fileno(), GLib.IO_IN | GLib.IO_HUP,
                          self._read_stream, "out")
        GLib.io_add_watch(self.proc.stderr.fileno(), GLib.IO_IN | GLib.IO_HUP,
                          self._read_stream, "err")
        return True

    def on_cancel(self, _button=None):
        if self.proc is not None and self.proc.poll() is None:
            self.proc.terminate()

    def on_browse(self, _button=None):
        if not self.interactive:
            return
        dlg = Gtk.FileDialog()
        dlg.save(self.get_root(), None, self._on_browse_done)

    def _on_browse_done(self, dlg, res, _ud=None):
        try:
            gfile = dlg.save_finish(res)
        except GLib.GError:      # cancelled
            return
        if gfile is not None:
            self.dest.set_text(gfile.get_path() or "")

    # -- backend I/O --------------------------------------------------------
    def _read_stream(self, fd, _cond, which):
        try:
            data = os.read(fd, 65536)
        except OSError:
            data = b""
        if not data:
            if which == "out":
                self._handle_line(self._outbuf)   # trailing partial line
                self._outbuf = b""
            self._check_eof()
            return False
        if which == "out":
            self._outbuf += data
            while b"\n" in self._outbuf:
                line, self._outbuf = self._outbuf.split(b"\n", 1)
                self._handle_line(line)
        else:
            self._errbuf = (self._errbuf + data)[-8192:]
        return True

    def _check_eof(self):
        if self.proc is not None:
            try:
                self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.proc.terminate()
        if self.state == "running":
            rc = self.proc.returncode if self.proc is not None else 1
            self.finalize(rc if rc is not None else 1)

    def _handle_line(self, raw):
        raw = (raw or b"").strip()
        if not raw.startswith(b"{"):
            return
        try:
            obj = json.loads(raw.decode("utf-8", "replace"))
        except (ValueError, UnicodeDecodeError):
            return
        if isinstance(obj, dict):
            self.on_event(obj)

    # -- events → UI --------------------------------------------------------
    def on_event(self, obj):
        et = obj.get("type")
        if et == "progress":
            self._show_progress(obj.get("pct"), obj.get("phase", ""))
        elif et == "phase":
            name = obj.get("name", "")
            self._set_status(PHASE_LABEL.get(name, name))
        elif et == "info":
            self._set_status(obj.get("msg", ""))
        elif et == "error":
            self.last_error = obj.get("msg", "")
        elif et == "result":
            self.finalize(int(obj.get("rc", 1)), obj.get("image"))

    def _show_progress(self, pct, phase):
        label = PHASE_LABEL.get(phase, phase)
        if isinstance(pct, (int, float)):
            self._stop_pulsing()
            self.progressbar.set_fraction(max(0.0, min(1.0, pct / 100.0)))
            self._set_status(f"{label} {int(pct)}%")
        else:
            if self._pulse_src is None:
                self._start_pulsing()
            self._set_status(label)

    def _start_pulsing(self):
        if self._pulse_src is None:
            self._pulse_src = GLib.timeout_add(400, self._do_pulse)

    def _stop_pulsing(self):
        if self._pulse_src is not None:
            GLib.source_remove(self._pulse_src)
            self._pulse_src = None

    def _do_pulse(self):
        if self.state != "running":
            self._pulse_src = None
            return False
        self.progressbar.pulse()
        return True

    def _set_status(self, text):
        self.status.set_text(text)
        self.progressbar.set_text(text)

    def set_running(self, running):
        self.start_btn.set_sensitive(not running)
        self.cancel_btn.set_sensitive(running)

    def finalize(self, rc, image=None):
        if self.state in ("done", "error"):
            return
        self._stop_pulsing()
        self.set_running(False)
        self.last_rc = rc
        if rc == 0:
            self.state = "done"
            self.progressbar.set_fraction(1.0)
            self._set_status("完了: " + (image or ""))
            self._notify("elio-backup 完了", "バックアップが完了しました")
            self._dialog_info("バックアップが完了しました:\n" + (image or ""))
        else:
            self.state = "error"
            errtail = self._errbuf.decode("utf-8", "replace").strip()
            self._set_status("失敗 (exit %d)" % rc)
            detail = self.last_error or errtail or "不明なエラー"
            self._notify("elio-backup エラー", "失敗しました (exit %d)" % rc)
            self._dialog_error("バックアップに失敗しました (exit %d):\n%s" % (rc, detail))

    # -- dialogs / notifications (interactive only) -------------------------
    def _notify(self, title, body):
        if Notify is None:
            return
        try:
            Notify.Notification.new(title, body, "drive-harddisk").show()
        except Exception:
            pass

    def _dialog_info(self, text):
        self._alert("elio-backup", text)

    def _dialog_error(self, text):
        self._alert("elio-backup エラー", text)

    def _alert(self, message, detail):
        if not self.interactive:
            return
        # GTK 4.10+ non-deprecated path; this frontend targets GTK 4.22.
        if not NEW_ALERT:
            self._notify(message, detail)
            return
        dlg = Gtk.AlertDialog(buttons=["_OK"])
        dlg.set_message(message)
        dlg.set_detail(detail)
        dlg.set_modal(True)
        dlg.set_default_button(0)
        dlg.set_cancel_button(0)
        dlg.show(self.get_root())


class App(Gtk.Application):
    def __init__(self):
        super().__init__(application_id=APP_ID)
        self.window = None

    def do_activate(self):
        if self.window is None:
            self.window = Gtk.ApplicationWindow(application=self)
            self.window.set_title("elio-backup")
            self.window.set_default_size(560, 520)
            self.window.set_child(BackupView(interactive=True))
        self.window.present()


def main():
    return App().run(None)


if __name__ == "__main__":
    import sys
    sys.exit(main())
