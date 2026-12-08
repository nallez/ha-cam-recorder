FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
      bash ffmpeg rclone jq tzdata curl ca-certificates coreutils util-linux unzip \
      python3 python3-venv python3-pip \
    && rm -rf /var/lib/apt/lists/*
# person detector: TFLite + a small COCO SSD MobileNet model
RUN python3 -m venv /opt/venv \
 && /opt/venv/bin/pip install --no-cache-dir "numpy<2" tflite-runtime==2.14.0
RUN mkdir /model \
 && curl -fsSL -o /tmp/m.zip https://storage.googleapis.com/download.tensorflow.org/models/tflite/coco_ssd_mobilenet_v1_1.0_quant_2018_06_29.zip \
 && unzip -o /tmp/m.zip -d /model && rm /tmp/m.zip
COPY run.sh detect.py /
RUN chmod +x /run.sh /detect.py
CMD ["/run.sh"]
