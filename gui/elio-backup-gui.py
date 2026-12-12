#!/usr/bin/env python3
"""elio-backup GTK3 frontend (PyGObject) with a resident AppIndicator icon.

Why GTK3: the resident tray icon needs AppIndicator3 (StatusNotifierItem),
a GTK3 library that cannot live in the same process as GTK4.

It talks to the elio-backup *backend* only through the NDJSON event protocol
(doc-elio-backup/protocol.md) and elevates privileged work via pkexec, so it
runs as an unprivileged user (Wayland-safe). One operation pair at a time.
"""
import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gtk, GLib, Pango  # noqa: E402

import json  # noqa: E402
import os  # noqa: E402
import re  # noqa: E402
import shutil  # noqa: E402
import subprocess  # noqa: E402
import sys  # noqa: E402

APP_ID = "com.github.elio.backup.gui"
INDICATOR_ID = "com.github.elio.backup"
APP_ICON = "com.github.elio.backup"           # .desktop launcher icon
TRAY_ICON = "com.github.elio.backup-symbolic"  # GNOME symbolic tray icon

try:  # silence libayatana-appindicator's "deprecated" notice
    GLib.log_set_handler("libayatana-appindicator",
                         GLib.LogLevelFlags.LEVEL_WARNING, lambda *a: None)
except Exception:
    pass


def _load_appindicator():
    import importlib
    for ns in ("AyatanaAppIndicator3", "AppIndicator3"):
        try:
            gi.require_version(ns, "0.1")
        except (ValueError, ImportError):
            continue
        try:
            return importlib.import_module("gi.repository." + ns)
        except Exception:
            continue
    return None


IND = _load_appindicator()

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

# id, label, src_kind, src_label, dst_kind, dst_label, destructive, args(src, dst)
OPERATIONS = [
    ("backup", "バックアップ", "part", "パーティション", "file", "保存先ファイル", False,
     lambda s, d: [s, d]),
    ("restore", "リストア", "file", "イメージ", "part", "リストア先パーティション", True,
     lambda s, d: ["restore", "%s:%s" % (s, d)]),
    ("dup", "パーティションコピー", "part", "元パーティション", "part", "先パーティション", True,
     lambda s, d: ["dup", "%s:%s" % (s, d)]),
    ("clone", "ディスククローン", "disk", "元ディスク", "disk", "先ディスク", True,
     lambda s, d: ["clone", s, d]),
    ("export", "ディスクエクスポート", "file", "イメージ", "file", "出力イメージ", False,
     lambda s, d: ["export", "-o", d, s]),
]
OP = {o[0]: o for o in OPERATIONS}

# 操作の簡易ヘルプ（選択に応じて表示）
OP_HELP = {
    "backup": "ブロックデバイスを圧縮してバックアップ（初回=フル、以降=増分）",
    "restore": "バックアップイメージをブロックデバイスへ書き戻す",
    "dup": "パーティションを別のデバイスへ直接コピー（圧縮なし）",
    "clone": "ディスク全体を複製（パーティションテーブル＋全パーティション）",
    "export": "パーティションイメージを VM 用ディスクイメージに統合",
}


def backend_bin():
    env = os.environ.get("ELIO_BACKUP_BIN")
    if env:
        return env
    if os.path.exists("/usr/bin/elio-backup"):
        return "/usr/bin/elio-backup"
    return shutil.which("elio-backup") or "elio-backup"


def backend_command():
    binpath = backend_bin()
    if os.geteuid() != 0 and shutil.which("pkexec"):
        return ["pkexec", binpath]
    return [binpath]


def _lsblk():
    try:
        out = subprocess.run(
            ["lsblk", "-b", "-n", "-P",
             "-o", "NAME,SIZE,FSTYPE,MOUNTPOINTS,TYPE"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            universal_newlines=True, check=True, timeout=10,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    return parse_lsblk(out)


_PAIR = re.compile(r'(\w+)="([^"]*)"')


def parse_lsblk(out):
    """Parse `lsblk -P -o NAME,SIZE,FSTYPE,MOUNTPOINTS,TYPE` (key="value"
    pairs, robust to empty fields) into dicts for partitions and disks."""
    devs = []
    for line in out.splitlines():
        kv = dict(_PAIR.findall(line))
        typ = kv.get("TYPE", "")
        if typ not in ("part", "disk"):
            continue
        size = kv.get("SIZE", "0")
        mp = kv.get("MOUNTPOINTS", "") or ""
        # lsblk joins multiple mountpoints with an escaped \x0a; show the first.
        first = mp.split("\\x0a")[0].split(",")[0]
        devs.append({
            "dev": "/dev/" + kv.get("NAME", ""),
            "size": int(size) if size.isdigit() else 0,
            "fstype": kv.get("FSTYPE", ""),
            "mount": first,
            "type": typ,
        })
    return devs


def list_partitions():
    # Backup/restore/dup sources: partitions, plus whole disks that carry a
    # filesystem or are mounted (e.g. /dev/nvme0n1 formatted ext4 with no
    # partition table). Partitioned raw disks (no fs) are excluded; they belong
    # in the clone/disk picker.
    return [d for d in _lsblk()
            if d["type"] == "part" or (d["fstype"] or d["mount"])]


def list_disks():
    return [d for d in _lsblk() if d["type"] == "disk"]


def human_size(nbytes):
    if nbytes <= 0:
        return "-"
    val = float(nbytes)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if val < 1024 or unit == "TiB":
            return f"{val:.0f}{unit}" if unit == "B" else f"{val:.1f}{unit}"
        val /= 1024
    return f"{val:.1f}TiB"


_ICON_FOR = {
    Gtk.MessageType.ERROR: "dialog-error",
    Gtk.MessageType.WARNING: "dialog-warning",
    Gtk.MessageType.INFO: "dialog-information",
    Gtk.MessageType.QUESTION: "dialog-question",
}


def text_dialog(title, body, command=None, mtype=Gtk.MessageType.INFO, transient=None):
    """Modal dialog whose text (and optional monospace command) are selectable
    so the user can copy them. Returns False if no display is available."""
    try:
        ok, _ = Gtk.init_check(None)
    except Exception:
        ok = False
    if not ok:
        return False
    dlg = Gtk.Dialog(title=title, transient_for=transient, modal=True)
    dlg.add_button("_OK", Gtk.ResponseType.OK)
    hbox = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
    hbox.set_border_width(12)
    hbox.pack_start(Gtk.Image.new_from_icon_name(
        _ICON_FOR.get(mtype, "dialog-information"), Gtk.IconSize.DIALOG), False, False, 0)
    vbox = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
    body_lbl = Gtk.Label(label=body)
    body_lbl.set_selectable(True)
    body_lbl.set_line_wrap(True)
    body_lbl.set_xalign(0)
    body_lbl.set_yalign(0)
    vbox.pack_start(body_lbl, False, False, 0)
    if command:
        cmd_lbl = Gtk.Label()
        cmd_lbl.set_markup("<tt>%s</tt>" % GLib.markup_escape_text(command))
        cmd_lbl.set_selectable(True)
        cmd_lbl.set_line_wrap(True)
        cmd_lbl.set_xalign(0)
        vbox.pack_start(cmd_lbl, False, False, 0)
    hbox.pack_start(vbox, True, True, 0)
    dlg.get_content_area().pack_start(hbox, True, True, 0)
    dlg.show_all()
    dlg.run()
    dlg.destroy()
    return True


def ask_yes_no(parent, body, yes="_OK", no="_キャンセル",
               mtype=Gtk.MessageType.WARNING):
    """Modal yes/no prompt. Default (and no-display fallback) is the safe
    side: cancelled/True is not chosen implicitly. Returns True only on 'yes'."""
    try:
        ok, _ = Gtk.init_check(None)
    except Exception:
        ok = False
    if not ok:
        return False
    dlg = Gtk.MessageDialog(transient_for=parent, modal=True, message_type=mtype,
                            buttons=Gtk.ButtonsType.NONE, text="確認")
    dlg.format_secondary_text(body)
    dlg.add_button(no, Gtk.ResponseType.CANCEL)
    yes_btn = dlg.add_button(yes, Gtk.ResponseType.OK)
    dlg.set_default_response(Gtk.ResponseType.CANCEL)   # safe default
    result = dlg.run() == Gtk.ResponseType.OK
    dlg.destroy()
    return result


class JobView(Gtk.Box):
    """Operation chooser + backend driver. Testable headless (no pickers)."""

    def __init__(self, interactive=True):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self.interactive = interactive
        self.proc = None
        self.state = "idle"          # idle | running | done | error
        self.last_rc = None
        self.last_error = ""
        self._outbuf = b""
        self._errbuf = b""
        self._pulse_src = None
        self.on_status = None        # tray hooks
        self.on_state = None
        self.on_quit = None          # set by App; performs quit (with confirm)

        self.set_border_width(12)
        self._build_ui()
        self._on_op_changed()

    def _build_ui(self):
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        row.pack_start(Gtk.Label(label="操作", xalign=0), False, False, 0)
        self.op = Gtk.ComboBoxText()
        for oid, label, *_ in OPERATIONS:
            self.op.append(oid, label)
        self.op.set_active_id("backup")
        self.op.connect("changed", lambda _w: self._on_op_changed())
        row.pack_start(self.op, True, True, 0)
        self.pack_start(row, False, False, 0)

        self.help_lbl = Gtk.Label(label="", xalign=0)
        self.help_lbl.set_line_wrap(True)
        self.help_lbl.set_valign(Gtk.Align.START)
        self.help_lbl.get_style_context().add_class("dim-label")
        self.pack_start(self.help_lbl, False, False, 0)

        self.src_label = Gtk.Label(label="", xalign=0)
        self.pack_start(self.src_label, False, False, 0)
        self.src = Gtk.Entry()
        self.src.set_hexpand(True)
        src_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        src_row.pack_start(self.src, True, True, 0)
        src_btn = Gtk.Button(label="選択…")
        src_btn.connect("clicked", lambda _b: self._pick("src"))
        src_row.pack_start(src_btn, False, False, 0)
        self.pack_start(src_row, False, False, 0)

        self.dst_label = Gtk.Label(label="", xalign=0)
        self.pack_start(self.dst_label, False, False, 0)
        self.dst = Gtk.Entry()
        self.dst.set_hexpand(True)
        dst_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        dst_row.pack_start(self.dst, True, True, 0)
        dst_btn = Gtk.Button(label="選択…")
        dst_btn.connect("clicked", lambda _b: self._pick("dst"))
        dst_row.pack_start(dst_btn, False, False, 0)
        self.pack_start(dst_row, False, False, 0)

        self.status = Gtk.Label(label="待機中", xalign=0)
        self.pack_start(self.status, False, False, 0)

        self.progressbar = Gtk.ProgressBar()
        self.progressbar.set_show_text(True)
        self.progressbar.set_fraction(0.0)
        self.pack_start(self.progressbar, False, False, 0)

        actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        actions.set_halign(Gtk.Align.END)
        self.run_btn = Gtk.Button(label="実行")
        self.run_btn.connect("clicked", self.on_run)
        self.cancel_btn = Gtk.Button(label="中止")
        self.cancel_btn.set_sensitive(False)
        self.cancel_btn.connect("clicked", self.on_cancel)
        self.quit_btn = Gtk.Button(label="終了")
        self.quit_btn.connect("clicked", self._on_quit)
        for b in (self.run_btn, self.cancel_btn, self.quit_btn):
            actions.pack_start(b, False, False, 0)
        self.pack_start(actions, False, False, 0)

    def _on_quit(self, _button=None):
        if self.on_quit:
            self.on_quit()
        else:
            top = self.get_toplevel()
            if top is not None:
                top.destroy()

    def current_op(self):
        return self.op.get_active_id() or "backup"

    def _on_op_changed(self):
        _, _l, sk, sl, dk, dl, _d, _fn = OP[self.current_op()]
        self.help_lbl.set_text(OP_HELP.get(self.current_op(), ""))
        self.src_label.set_text(sl)
        self.dst_label.set_text(dl)
        self._src_kind, self._dst_kind = sk, dk

    def build_argv(self):
        """Return the backend argv tail for the current selection, or None."""
        src = self.src.get_text().strip()
        dst = self.dst.get_text().strip()
        if not src or not dst:
            return None
        return list(OP[self.current_op()][7](src, dst))

    def on_run(self, _button=None):
        argv = self.build_argv()
        if argv is None:
            self._dialog_error("入力と出力を指定してください")
            return
        if OP[self.current_op()][6] and self.interactive:
            if not self._confirm("対象が上書きされる可能性があります。続行しますか？"):
                return
        self.start(backend_command() + argv + ["--yes", "--json"])

    def _pick(self, which):
        kind = self._src_kind if which == "src" else self._dst_kind
        entry = self.src if which == "src" else self.dst
        if not self.interactive:
            return
        if kind == "file":
            path = self._pick_file(save=(self.current_op() in ("backup", "export") and which == "dst"))
        else:
            path = self._pick_device(kind)
        if path:
            entry.set_text(path)

    def _pick_file(self, save):
        action = Gtk.FileChooserAction.SAVE if save else Gtk.FileChooserAction.OPEN
        dlg = Gtk.FileChooserDialog(title="ファイルを選択", transient_for=self.get_toplevel(),
                                    action=action)
        dlg.add_buttons("_キャンセル", Gtk.ResponseType.CANCEL,
                        "_選択", Gtk.ResponseType.OK)
        path = None
        if dlg.run() == Gtk.ResponseType.OK:
            path = dlg.get_filename()
        dlg.destroy()
        return path

    _DEV_COLS = (130, 72, 110)   # fixed widths for device/size/fstype; mount takes the rest

    def _dev_row(self, cells, bold=False):
        box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        box.set_border_width(0)
        attrs = Pango.AttrList()
        if bold:
            attrs.insert(Pango.attr_weight_new(Pango.Weight.BOLD))
        for i, text in enumerate(cells):
            lbl = Gtk.Label()
            lbl.set_text(text)
            lbl.set_xalign(0)
            lbl.set_ellipsize(Pango.EllipsizeMode.END)
            if i < len(self._DEV_COLS):
                lbl.set_size_request(self._DEV_COLS[i], -1)
            else:
                lbl.set_hexpand(True)   # last column (mount) absorbs remaining width
            if bold:
                lbl.set_attributes(attrs)
            box.pack_start(lbl, False, False, 0)
        row = Gtk.ListBoxRow()
        row.add(box)
        return row

    def _pick_device(self, kind):
        devs = list_disks() if kind == "disk" else list_partitions()
        dlg = Gtk.Dialog(title="デバイスを選択", transient_for=self.get_toplevel(), modal=True)
        dlg.add_buttons("_キャンセル", Gtk.ResponseType.CANCEL, "_選択", Gtk.ResponseType.OK)
        sw = Gtk.ScrolledWindow()
        sw.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        sw.set_min_content_height(240)
        lb = Gtk.ListBox()

        header = self._dev_row(["デバイス", "サイズ", "FS", "マウント"], bold=True)
        header.set_selectable(False)
        header.set_sensitive(False)
        lb.add(header)                      # index 0; data rows start at 1
        for p in devs:
            lb.add(self._dev_row([
                p["dev"], human_size(p["size"]),
                p["fstype"] or "-", p["mount"] or "-",
            ]))

        sw.add(lb)
        area = dlg.get_content_area()
        area.pack_start(sw, True, True, 0)
        dlg.set_default_size(480, 320)
        dlg.show_all()

        chosen = None
        if dlg.run() == Gtk.ResponseType.OK:
            row = lb.get_selected_row()
            if row is not None and row.get_index() >= 1:
                chosen = devs[row.get_index() - 1]["dev"]
        dlg.destroy()
        return chosen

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
            self._emit_state()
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
        self._emit_state()
        return True

    def on_cancel(self, _button=None):
        if self.proc is not None and self.proc.poll() is None:
            self.proc.terminate()

    # -- backend I/O --------------------------------------------------------
    def _read_stream(self, fd, _cond, which):
        try:
            data = os.read(fd, 65536)
        except OSError:
            data = b""
        if not data:
            if which == "out":
                self._handle_line(self._outbuf)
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
        if self.on_status:
            self.on_status(text)

    def _emit_state(self):
        if self.on_state:
            self.on_state(self.state)

    def set_running(self, running):
        self.run_btn.set_sensitive(not running)
        self.cancel_btn.set_sensitive(running)

    def finalize(self, rc, image=None):
        if self.state in ("done", "error"):
            return
        self._stop_pulsing()
        self.set_running(False)
        self.last_rc = rc
        op = OP[self.current_op()][1]
        if rc == 0:
            self.state = "done"
            self.progressbar.set_fraction(1.0)
            self._set_status("完了: " + (image or ""))
            self._notify("elio-backup 完了", op + "が完了しました")
            self._dialog_info(op + "が完了しました:\n" + (image or ""))
        else:
            self.state = "error"
            errtail = self._errbuf.decode("utf-8", "replace").strip()
            self._set_status("失敗 (exit %d)" % rc)
            detail = self.last_error or errtail or "不明なエラー"
            self._notify("elio-backup エラー", op + "に失敗しました (exit %d)" % rc)
            self._dialog_error(op + "に失敗しました (exit %d):\n%s" % (rc, detail))
        self._emit_state()

    # -- dialogs / notifications --------------------------------------------
    def _notify(self, title, body):
        if Notify is None:
            return
        try:
            Notify.Notification.new(title, body, "drive-harddisk").show()
        except Exception:
            pass

    def _dialog_info(self, text):
        self._dialog(Gtk.MessageType.INFO, "elio-backup", text)

    def _dialog_error(self, text):
        self._dialog(Gtk.MessageType.ERROR, "elio-backup エラー", text)

    def _dialog(self, mtype, title, text):
        if not self.interactive:
            return
        text_dialog(title, text, mtype=mtype, transient=self.get_toplevel())

    def _confirm(self, text):
        if not self.interactive:
            return True
        dlg = Gtk.MessageDialog(transient_for=self.get_toplevel(), modal=True,
                                message_type=Gtk.MessageType.WARNING,
                                buttons=Gtk.ButtonsType.OK_CANCEL, text="確認")
        dlg.format_secondary_text(text)
        ok = dlg.run() == Gtk.ResponseType.OK
        dlg.destroy()
        return ok


class Tray:
    def __init__(self, app, window, view):
        self.app, self.window, self.view = app, window, view
        self.indicator = None
        if IND is None:
            return
        try:
            self.indicator = IND.Indicator.new(
                INDICATOR_ID, TRAY_ICON, IND.IndicatorCategory.APPLICATION_STATUS)
        except Exception:
            self.indicator = None
            return
        # When run from the source tree, teach the indicator where our icons
        # live so the symbolic resolves before the package is installed.
        icons = os.path.join(os.path.dirname(os.path.abspath(__file__)), "icons")
        if os.path.isdir(os.path.join(icons, "hicolor")):
            try:
                self.indicator.set_icon_theme_path(icons)
            except Exception:
                pass
        # new(id, icon_name, category) does NOT set visibility; the default
        # status is PASSIVE (hidden). We must set ACTIVE for the icon to show.
        self.indicator.set_status(IND.IndicatorStatus.ACTIVE)
        self.indicator.set_menu(self._build_menu())
        self.view.on_status = self._on_status
        self.view.on_state = self._on_state

    def _build_menu(self):
        menu = Gtk.Menu()
        # GNOME HIG: the panel shows only the icon. Status text lives in a
        # read-only menu item (insensitive), not as an icon label.
        self.status_item = Gtk.MenuItem(label="待機中")
        self.status_item.set_sensitive(False)
        show = Gtk.MenuItem(label="開く…")
        show.connect("activate", lambda _m: self._present())
        quit_ = Gtk.MenuItem(label="終了")
        quit_.connect("activate", lambda _m: self.app.request_quit())
        for item in (self.status_item, Gtk.SeparatorMenuItem(), show,
                     Gtk.SeparatorMenuItem(), quit_):
            menu.append(item)
        menu.show_all()
        return menu

    def _present(self):
        self.window.show_all()
        self.window.present()

    def _set_status_item(self, text):
        if getattr(self, "status_item", None):
            self.status_item.set_label(text if len(text) <= 48 else text[:47] + "…")

    def _on_status(self, text):
        self._set_status_item(text)

    def _on_state(self, state):
        if not self.indicator:
            return
        if state == "running":
            self.indicator.set_status(IND.IndicatorStatus.ATTENTION)
        elif state == "done":
            self.indicator.set_status(IND.IndicatorStatus.ACTIVE)
            self._set_status_item("完了")
        elif state == "error":
            self.indicator.set_status(IND.IndicatorStatus.ATTENTION)
            self._set_status_item("失敗")
        else:
            self.indicator.set_status(IND.IndicatorStatus.ACTIVE)
            self._set_status_item("待機中")


class App(Gtk.Application):
    def __init__(self):
        super().__init__(application_id=APP_ID)
        self.window = None
        self.view = None
        self.tray = None

    def do_activate(self):
        if self.window is None:
            self.window = Gtk.ApplicationWindow(application=self)
            self.window.set_title("Elio バックアップ")
            self.window.set_default_size(520, -1)   # compact: hug content height
            self.window.set_icon_name(APP_ICON)     # full-colour app icon for the window
            self.view = JobView(interactive=True)
            self.view.on_quit = self.request_quit
            self.window.add(self.view)
            self.tray = Tray(self, self.window, self.view)
            self.window.connect("delete-event", self._on_delete)
        self.window.show_all()
        self.window.present()

    def request_quit(self):
        # Shared by the tray "終了" and the window's 終了 button.
        if self.view and self.view.state == "running":
            if not ask_yes_no(self.window, "実行中です。中止して終了しますか？", yes="_中止して終了"):
                return
            self.view.on_cancel()
        self.quit()

    def _on_delete(self, *_):
        # Closing hides to the resident icon; the operation keeps running in
        # the background, so only confirm that when it is in progress.
        if self.view.state == "running":
            if not ask_yes_no(self.window,
                              "実行中です。閉じてもバックグラウンドで継続します。よろしいですか？",
                              yes="_閉じる"):
                return True          # keep the window open
        self.window.hide()
        return True


MISSING_IND_BODY = ("AppIndicator3 がインストールされていないため、常駐アイコンを起動できません。\n"
                    "次をインストールして再実行してください:")
MISSING_IND_CMD = "sudo apt install gir1.2-ayatanaappindicator3-0.1"


def _fatal_error(body, command=None):
    """Show an error dialog when a display is available, else stderr.
    Returns True if a dialog was shown."""
    if text_dialog("elio-backup", body, command=command, mtype=Gtk.MessageType.ERROR):
        return True
    return False


def main():
    if IND is None:
        sys.stderr.write("エラー: %s\n  %s\n" % (MISSING_IND_BODY, MISSING_IND_CMD))
        _fatal_error(MISSING_IND_BODY, MISSING_IND_CMD)
        return 1
    # WM_CLASS instance so the .desktop StartupWMClass matches the running app.
    GLib.set_prgname("elio-backup-gui")
    return App().run(None)


if __name__ == "__main__":
    sys.exit(main())
