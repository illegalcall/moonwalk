import asyncio
import json
import time

import numpy as np

CHANGE_TIMEOUT_S = 1.0


def ax_snapshot(s):
    return ((s.frontmost_app, s.ax_app, s.ax_window, s.window_title, s.window_text),
            [dict(e) for e in s.ax.values()])


def ax_state(snapshot):
    metadata, elements = snapshot
    return metadata, tuple(sorted(json.dumps({k: v for k, v in e.items() if k != 'id'}, sort_keys=True) for e in elements))


def pixels(frame):
    return frame.image.reformat(width=128, height=80, format='gray').to_ndarray().astype(np.int16)


class Observation:
    def __init__(self, s):
        self.ax = ax_snapshot(s)
        self.signature = None
        self.frame = s.frame
        self.recent = list(s.recent)[-3:]
        self.window = s.window_frame
        self.screen = dict(s.screen or {})
        self.baseline = self.stable = None
        self.prepared = False

    def changed(self, s):
        if self.signature is None:
            self.signature = ax_state(self.ax)
        if ax_state(ax_snapshot(s)) != self.signature:
            return True
        if self.frame is None or s.frame is None or s.frame is self.frame or len(self.recent) < 2:
            return False
        if not self.prepared:
            self.prepared = True
            self.baseline = pixels(self.frame)
            old = [pixels(f) for f in self.recent]
            motion = np.any([np.abs(b - a) > 12 for a, b in zip(old, old[1:])], axis=0)
            # Ignore tiles that were already moving before the command.
            moving = motion.reshape(10, 8, 16, 8).any(axis=(1, 3))
            self.stable = ~moving.repeat(8, axis=0).repeat(8, axis=1)
            if self.window:
                x, y, w, h = self.window
                sw, sh = max(1, self.screen.get('width', 1)), max(1, self.screen.get('height', 1))
                x -= self.screen.get('x', 0)
                y -= self.screen.get('y', 0)
                region = np.zeros_like(self.stable)
                region[max(0, int(y * 80 / sh)):max(0, int((y + h) * 80 / sh)),
                       max(0, int(x * 128 / sw)):max(0, int((x + w) * 128 / sw))] = True
                self.stable &= region
        changed = (np.abs(pixels(s.frame) - self.baseline) > 12) & self.stable
        return int(changed.sum()) >= max(16, int(self.stable.sum() * 0.02))

    async def wait(self, s, timeout=CHANGE_TIMEOUT_S):
        end = time.monotonic() + timeout
        while not s.takeover.is_set():
            if self.changed(s):
                return True
            if time.monotonic() >= end:
                break
            await asyncio.sleep(0.01)
        return False


UNCONFIRMED = ', but I could not confirm the result'  # said to the user
UNCHANGED = 'nothing changed on the screen after it'  # the same, told to the planner


def no_change(cmd):
    action = cmd['action']
    if action == 'key':
        sent = 'Pressed ' + '+'.join(cmd['keys'])
    elif action == 'shortcut':
        sent = 'Pressed the ' + cmd['name'].replace('_', ' ') + ' shortcut'
    elif action == 'click':
        target = cmd.get('target')
        name = cmd.get('name') or (target.get('name') if isinstance(target, dict) else None)
        sent = 'Clicked ' + (name or 'the control')
    elif action == 'open_app':
        sent = 'Requested ' + cmd.get('app', 'the app') + ' to open'
    else:
        sent = 'Sent the ' + action.replace('_', ' ') + ' command'
    return sent + UNCONFIRMED + '.'
