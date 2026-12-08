#!/opt/venv/bin/python
"""Person detector for one camera.

The recorder's own ffmpeg (the one saving the camera's low-resolution stream) also writes the newest picture,
300x300, about 3 times a second to a small PPM file. This program looks at that file, runs a cheap
frame-difference check on every new picture and only when the picture changed runs a small neural network
(SSD MobileNet, TFLite) to see whether a PERSON is in it. A person prints one line the recorder picks up:

    TRIGGER <camera> <epoch> <score>

(No extra connection to the camera is needed: these cameras only serve a few RTSP clients at once.)

usage: detect.py <camera> <frame file> [<human switch entity> [<event-recording switch entity>]]
Detection pauses while either switch is "off". Confidence comes from input_number.human_detection_confidence.
"""
import json
import os
import sys
import time
import urllib.request

import numpy as np
from tflite_runtime.interpreter import Interpreter

CAM, FRAME_FILE = sys.argv[1], sys.argv[2]
SWITCHES = [s for s in sys.argv[3:5] if s]
API = "http://supervisor/core/api"
TOKEN = os.environ.get("SUPERVISOR_TOKEN", "")
CONF_ENTITY = "input_number.human_detection_confidence"
DEFAULT_CONF = 0.55

SIZE = 300
FRAME_BYTES = SIZE * SIZE * 3
CHANGE_PIXEL = 25        # a gray pixel counts as "changed" when it differs by more than this (0-255)
CHANGE_FRACTION = 0.004  # fraction of changed pixels that wakes the detector
ACTIVE_FRAMES = 6        # keep running the detector this many frames after the last change
PERSON_CLASS = 0         # class 0 = "person" in this COCO model (labelmap line 1 after the "???" line)
MIN_GAP = 20             # seconds between two TRIGGER lines of this camera
STALE = 6                # a picture older than this many seconds means the stream is down


def log(msg):
    print("[human %s] %s" % (CAM, msg), flush=True)


def ha_state(entity):
    if not TOKEN:
        return None
    req = urllib.request.Request("%s/states/%s" % (API, entity), headers={"Authorization": "Bearer " + TOKEN})
    try:
        return json.load(urllib.request.urlopen(req, timeout=5)).get("state")
    except Exception:
        return None


def enabled():
    return all(ha_state(s) != "off" for s in SWITCHES)


def confidence():
    try:
        return min(0.95, max(0.2, float(ha_state(CONF_ENTITY))))
    except Exception:
        return DEFAULT_CONF


interp = Interpreter(model_path="/model/detect.tflite", num_threads=2)
interp.allocate_tensors()
inp = interp.get_input_details()[0]["index"]
outs = sorted(interp.get_output_details(), key=lambda d: d["index"])  # boxes, classes, scores, count


def best_person(frame):
    interp.set_tensor(inp, frame.reshape(1, SIZE, SIZE, 3))
    interp.invoke()
    classes = interp.get_tensor(outs[1]["index"])[0]
    scores = interp.get_tensor(outs[2]["index"])[0]
    best = 0.0
    for c, s in zip(classes, scores):
        if int(c) == PERSON_CLASS and s > best:
            best = float(s)
    return best


def load_frame():
    """newest picture as a flat uint8 array, or None when there is no fresh one"""
    try:
        st = os.stat(FRAME_FILE)
        data = open(FRAME_FILE, "rb").read()
    except OSError:
        return None, 0
    if time.time() - st.st_mtime > STALE:
        return None, st.st_mtime
    cut = data.find(b"255\n")
    if cut < 0 or len(data) - (cut + 4) < FRAME_BYTES:
        return None, st.st_mtime
    return np.frombuffer(data, dtype=np.uint8, offset=cut + 4, count=FRAME_BYTES), st.st_mtime


log("started, model loaded")
prev = None
active = 0
conf = confidence()
on = enabled()
last_check = last_stat = started = time.time()
last_trigger = 0.0
last_mtime = 0.0
seen_frames = False
frames = gated = runs = hits = 0
top = 0.0
while True:
    time.sleep(0.25)
    now = time.time()
    if now - last_check > 30:
        last_check = now
        was = on
        on = enabled()
        conf = confidence()
        if on != was:
            log("switched %s" % ("on" if on else "off"))
            prev = None
    if not on:
        continue
    frame, mtime = load_frame()
    if frame is None or mtime == last_mtime:
        if frame is None and seen_frames:
            seen_frames = False
            log("no fresh pictures (stream down or detection off in the recorder)")
            prev = None
        continue
    last_mtime = mtime
    if not seen_frames:
        seen_frames = True
        log("receiving pictures")
    frames += 1
    gray = frame.reshape(SIZE, SIZE, 3)[::5, ::5].mean(axis=2)
    if prev is not None and (np.abs(gray - prev) > CHANGE_PIXEL).mean() > CHANGE_FRACTION:
        active = ACTIVE_FRAMES
        gated += 1
    prev = gray
    if active > 0:
        active -= 1
        runs += 1
        score = best_person(frame)
        top = max(top, score)
        if score >= conf:
            hits += 1
            if now - last_trigger >= MIN_GAP:
                last_trigger = now
                print("TRIGGER %s %d %.2f" % (CAM, int(now) - 1, score), flush=True)
    if now - last_stat > (120 if gated else 600):
        log("last %ds: %d pictures, %d with movement, %d detector runs, %d person hits, best score %.2f (limit %.2f)"
            % (now - started, frames, gated, runs, hits, top, conf))
        started = last_stat = now
        frames = gated = runs = hits = 0
        top = 0.0
