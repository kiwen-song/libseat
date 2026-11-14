# 常驻 OCR 服务：模型在启动时加载一次，非 root 运行，仅供内网访问。
FROM python:3.12-slim-bookworm
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 OCR_LISTEN_HOST=0.0.0.0 OCR_LISTEN_PORT=7791
RUN apt-get update && apt-get install -y --no-install-recommends libgl1 libglib2.0-0 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --home /app ocr
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY solver.py server.py ./
USER ocr
EXPOSE 7791
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD python -c "import os,sys,json,urllib.request as u; r=u.urlopen(u.Request('http://127.0.0.1:7791/internal/healthz', headers={'Authorization':'Bearer '+os.environ['OCR_INTERNAL_TOKEN']}), timeout=3); sys.exit(0 if json.load(r).get('ready') else 1)"
STOPSIGNAL SIGTERM
CMD ["python", "-s", "server.py"]
