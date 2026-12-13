import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';
import Clutter from 'gi://Clutter';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';

const BRASS = '#c99b4a';

const Dial = GObject.registerClass({
    GTypeName: 'SideBDial',
}, class Dial extends St.DrawingArea {
    _init() {
        super._init({width: 24, height: 20, reactive: false, can_focus: false});
        this._fraction = null;
        this.connect('repaint', area => this._draw(area));
    }

    setFraction(value) {
        this._fraction = value;
        this.queue_repaint();
    }

    _draw(area) {
        const cr = area.get_context();
        cr.setSourceRGBA(0.79, 0.61, 0.29, 0.9);
        cr.setLineWidth(1);
        const cx = 12, cy = 15, radius = 10;
        for (let i = 0; i < 5; i++) {
            const angle = Math.PI + Math.PI * i / 4;
            const inner = radius - (i === 0 || i === 4 ? 1 : 3);
            cr.moveTo(cx + Math.cos(angle) * inner, cy + Math.sin(angle) * inner);
            cr.lineTo(cx + Math.cos(angle) * radius, cy + Math.sin(angle) * radius);
        }
        cr.stroke();
        if (this._fraction !== null) {
            const angle = Math.PI + Math.PI * this._fraction;
            cr.setLineWidth(1.7);
            cr.moveTo(cx, cy);
            cr.lineTo(cx + Math.cos(angle) * 8, cy + Math.sin(angle) * 8);
            cr.stroke();
        }
        cr.$dispose();
    }
});

export default class SideBExtension extends Extension {
    enable() {
        this._modeFile = GLib.getenv('TIMEOFF_MODE_FILE') || '/tmp/timeoff_mode';
        this._stateDir = GLib.getenv('PLAY_TRACK_STATE_DIR') || '/tmp';
        this._session = '';
        this._homeMode = false;
        this._hasPlayerState = false;
        this._requesting = false;
        this._generation = 0;
        this._layout = null;
        this._desktop = new Gio.Settings({schema_id: 'org.gnome.desktop.interface'});
        this._animationsEnabled = this._desktop.get_boolean('enable-animations');
        this._motionId = this._desktop.connect('changed::enable-animations', () => {
            this._animationsEnabled = this._desktop.get_boolean('enable-animations');
            if (!this._animationsEnabled)
                this._dial.setFraction(null);
        });
        this._buildActor();
        this._watchMode();
        this._syncMode();
        this._timer = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 1, () => {
            this._syncMode();
            if (this._homeMode)
                this._refresh();
            return GLib.SOURCE_CONTINUE;
        });
    }

    disable() {
        if (this._timer)
            GLib.source_remove(this._timer);
        if (this._monitor) {
            this._monitor.cancel();
            this._monitor = null;
        }
        if (this._motionId)
            this._desktop.disconnect(this._motionId);
        this._hide();
        this._indicator?.destroy();
        this._indicator = null;
        this._box = null;
    }

    _buildActor() {
        this._indicator = new PanelMenu.Button(0, 'Side B', true);
        this._indicator.reactive = false;
        this._indicator.can_focus = false;
        this._indicator.y_align = Clutter.ActorAlign.CENTER;
        this._indicator.height = 24;
        this._indicator.set_style('padding: 0; -minimum-hpadding: 0px; -natural-hpadding: 0px;');
        this._box = new St.BoxLayout({
            style: 'spacing: 5px; padding: 0 5px; max-width: 192px; height: 24px;',
            reactive: false,
            can_focus: false,
        });
        this._dial = new Dial();
        this._transport = new St.Label({
            text: '',
            style: `color: ${BRASS}; font-size: 13px;`,
            reactive: false,
            can_focus: false,
        });
        this._title = new St.Label({
            text: '',
            style: 'color: #c9d8d1; font-size: 12px; max-width: 142px;',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
            reactive: false,
            can_focus: false,
        });
        this._title.clutter_text.set_ellipsize(3); // Pango.EllipsizeMode.END
        this._title.set_width(128);
        this._box.add_child(this._dial);
        this._box.add_child(this._transport);
        this._box.add_child(this._title);
        this._indicator.add_child(this._box);
        Main.panel.addToStatusArea('side-b', this._indicator, 1, 'right');
        this._indicator.hide();
    }

    _layoutForSpace() {
        if (!this._indicator)
            return;
        const panel = Main.panel;
        const monitor = Main.layoutManager.findMonitorForActor(panel);
        const workArea = monitor && Main.layoutManager.getWorkAreaForMonitor(monitor.index);
        const centerOffset = workArea ? 2 * (workArea.x - monitor.x) + workArea.width - monitor.width : 0;
        const [, centerWidth] = panel._centerBox.get_preferred_width(-1);
        const rightWidth = panel._rightBox.get_children()
            .filter(child => child.visible && child !== this._indicator.container)
            .reduce((width, child) => width + child.get_preferred_width(-1)[1], 0);
        // Shell allocates each side independently of the centred clock.
        const sideWidth = Math.floor((panel.get_width() - centerWidth + centerOffset) / 2);
        const free = Math.max(0, sideWidth - rightWidth);
        const next = free >= 120 ? 'full' : free >= 48 ? 'compact' : free >= 32 ? 'mark' : 'hidden';
        if (next !== this._layout) {
            this._layout = next;
            this._dial.visible = next === 'full' || next === 'compact';
            this._title.visible = next === 'full';
            this._box.set_style(next === 'full'
                ? 'spacing: 5px; padding: 0 5px; max-width: 192px; height: 24px;'
                : next === 'compact'
                    ? 'spacing: 2px; padding: 0 4px; max-width: 48px; height: 24px;'
                    : 'spacing: 0; padding: 0; max-width: 16px; height: 24px;');
        }
        if (next === 'full') {
            const [, markWidth] = this._transport.get_preferred_width(-1);
            const titleWidth = Math.min(128, free - this._dial.width - markWidth - 20);
            if (this._title.width !== titleWidth)
                this._title.set_width(titleWidth);
        }
        if (!this._homeMode || !this._hasPlayerState || next === 'hidden')
            this._indicator.hide();
        else
            this._indicator.show();
    }

    _watchMode() {
        const file = Gio.File.new_for_path(GLib.path_get_dirname(this._modeFile));
        try {
            this._monitor = file.monitor_directory(Gio.FileMonitorFlags.WATCH_MOVES, null);
            this._monitor.connect('changed', (_monitor, file, other) => {
                if (file.get_path() === this._modeFile || other?.get_path() === this._modeFile)
                    this._syncMode();
            });
        } catch (_e) {
            // The one-second state check remains as a fallback.
        }
    }

    _isHome() {
        try {
            return GLib.file_test(this._modeFile, GLib.FileTest.IS_REGULAR) &&
                GLib.access(this._modeFile, 4) === 0;
        } catch (_e) {
            return false;
        }
    }

    _syncMode() {
        if (!this._isHome()) {
            this._hide();
            return;
        }
        if (!this._homeMode) {
            this._homeMode = true;
            this._refresh();
        }
    }

    _hide() {
        this._homeMode = false;
        this._clearPlayer();
        this._generation++;
        this._requesting = false;
        this._session = '';
    }

    _clearPlayer() {
        this._hasPlayerState = false;
        this._indicator.hide();
        this._title.set_text('');
        this._transport.set_text('');
        this._dial.setFraction(null);
    }

    _refresh() {
        if (!this._homeMode || this._requesting || !this._isHome())
            return;
        let session;
        try {
            session = new TextDecoder().decode(
                GLib.file_get_contents(`${this._stateDir}/current_music_session.txt`)[1]).trim();
        } catch (_e) {
            this._clearPlayer();
            return;
        }
        if (!/^[A-Za-z0-9_-]+$/.test(session)) {
            this._clearPlayer();
            return;
        }
        this._session = session;
        this._requesting = true;
        const generation = this._generation;
        this._readPlayer(session, generation).then(state => {
            if (generation !== this._generation)
                return;
            this._requesting = false;
            if (!state || !this._isHome()) {
                this._clearPlayer();
                return;
            }
            this._hasPlayerState = true;
            this._session = session;
            this._title.set_text(GLib.path_get_basename(state.path).replace(/\.[^.]+$/, '').replaceAll('_', ' '));
            this._transport.set_text(state.pause ? 'Ⅱ' : '►');
            this._dial.setFraction(this._animationsEnabled && state.duration > 0
                ? Math.max(0, Math.min(1, state.position / state.duration)) : null);
            this._layoutForSpace();
        }).catch(() => {
            if (generation === this._generation) {
                this._requesting = false;
                this._clearPlayer();
            }
        });
    }

    async _readPlayer(session, generation) {
        const client = new Gio.SocketClient();
        client.set_timeout(1);
        const address = new Gio.UnixSocketAddress({path: `${GLib.get_home_dir()}/.mpv_sockets/${session}.sock`});
        const connection = await new Promise((resolve, reject) => client.connect_async(address, null, (c, result) => {
            try { resolve(c.connect_finish(result)); } catch (e) { reject(e); }
        }));
        const input = new Gio.DataInputStream({base_stream: connection.get_input_stream()});
        const output = connection.get_output_stream();
        const values = {};
        try {
            const properties = ['path', 'pause', 'time-pos', 'duration'];
            const payload = properties.map((property, index) =>
                JSON.stringify({command: ['get_property', property], request_id: index + 1})).join('\n') + '\n';
            await new Promise((resolve, reject) => output.write_all_async(
                new TextEncoder().encode(payload), GLib.PRIORITY_DEFAULT, null, (stream, result) => {
                    try { stream.write_all_finish(result); resolve(); } catch (e) { reject(e); }
                }));
            while (Object.keys(values).length < properties.length) {
                if (generation !== this._generation || !this._isHome())
                    return null;
                const line = await new Promise((resolve, reject) => input.read_line_async(
                    GLib.PRIORITY_DEFAULT, null, (stream, result) => {
                        try { resolve(stream.read_line_finish(result)[0]); } catch (e) { reject(e); }
                    }));
                if (!line)
                    return null;
                const response = JSON.parse(new TextDecoder().decode(line));
                const property = properties[response.request_id - 1];
                if (property)
                    values[property] = response.error === 'success' ? response.data : null;
            }
        } finally {
            connection.close(null);
        }
        if (typeof values.path !== 'string' || typeof values.pause !== 'boolean')
            return null;
        return {path: values.path, pause: values.pause, position: Number(values['time-pos']) || 0,
            duration: Number(values.duration) || 0};
    }
}
