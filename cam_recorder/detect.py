#!/opt/venv/bin/python
"""Person detector for one camera.

Reads the camera's low-resolution RTSP stream through ffmpeg (3 frames per second, 300x300), runs a cheap
frame-difference check on every frame and only when the picture changed runs a small neural network (SSD
MobileNet, TFLite) to see whether a PERSON is in it. A person prints one line the recorder picks up:

    TRIGGER <camera> <epoch> <score>

usage: detect.py <camera> <rtsp url> [<human switch entity> [<event-recording switch entity>]]
Detection pauses while either switch is "off". Confidence comes from input_number.human_detection_confidence.
"""
import json
import os
import subprocess
import sys
import time
import urllib.request

import numpy as np
from tflite_runtime.interpreter import Interpreter

CAM, URL = sys.argv[1], sys.argv[2]
SWITCHES = [s for s in sys.argv[3:5] if s]
API = "http://supervisor/core/api"
TOKEN = os.environ.get("SUPERVISOR_TOKEN", "")
CONF_ENTITY = "input_number.human_detection_confidence"
DEFAULT_CONF = 0.55

FPS = 3
SIZE = 300
FRAME_BYTES = SIZE * SIZE * 3
CHANGE_PIXEL = 25        # a gray pixel counts as "changed" when it differs by more than this (0-255)
CHANGE_FRACTION = 0.004  # fraction of changed pixels that wakes the detector
ACTIVE_FRAMES = 6        # keep running the detector this many frames after the last change
PERSON_CLASS = 0         # class 0 = "person" in this COCO model (labelmap line 1 after the "???" line)
MIN_GAP = 20             # seconds between two TRIGGER lines of this camera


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


def read_frame(proc):
    buf = proc.stdout.read(FRAME_BYTES)
    return buf if buf and len(buf) == FRAME_BYTES else None


def run_stream():
    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "warning", "-rtsp_transport", "tcp", "-timeout", "15000000",
           "-threads", "1", "-analyzeduration", "20000000", "-probesize", "20000000", "-i", URL, "-an", "-vf", "fps=%d,scale=%d:%d" % (FPS, SIZE, SIZE),
           "-pix_fmt", "rgb24", "-f", "rawvideo", "-"]
    errfile = "/tmp/ff_%s.log" % CAM
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=open(errfile, "w"), bufsize=FRAME_BYTES * 4)
    prev = None
    active = 0
    conf = confidence()
    last_check = last_stat = started = time.time()
    last_trigger = 0.0
    frames = gated = runs = hits = 0
    top = 0.0
    try:
        while True:
            buf = read_frame(proc)
            if buf is None:
                try:
                    tail = " | ".join(open(errfile).read().strip().splitlines()[-6:])
                except Exception:
                    tail = ""
                log("stream ended after %d frames: %s" % (frames, tail[:600].replace(URL, "<url>")))
                return
            frames += 1
            now = time.time()
            if frames == 1:
                log("stream open, receiving frames")
            if now - last_check > 30:
                last_check = now
                if not enabled():
                    log("switched off, stopping")
                    return
                conf = confidence()
            frame = np.frombuffer(buf, dtype=np.uint8)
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
                last_stat = now
                log("last %ds: %d frames, %d with movement, %d detector runs, %d person hits, best score %.2f (limit %.2f)"
                    % (now - started, frames, gated, runs, hits, top, conf))
                started = now
                frames = gated = runs = hits = 0
                top = 0.0
    finally:
        proc.kill()
        proc.wait()


log("started, model loaded")
while True:
    if enabled():
        try:
            run_stream()
        except Exception as e:  # keep going whatever happens
            log("error: %r" % (e,))
        time.sleep(10)
    else:
        time.sleep(30)
