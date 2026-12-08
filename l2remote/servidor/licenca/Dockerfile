# Serviço de licenças do L2Remote (API para os técnicos + painel do administrador).
FROM python:3.12-slim-bookworm
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir --require-hashes --only-binary=:all: -r /app/requirements.txt \
    && useradd --system --uid 10001 --home /data l2r
COPY app.py /app/app.py
USER l2r
WORKDIR /data
EXPOSE 21114 21120
CMD ["python", "-I", "/app/app.py"]
