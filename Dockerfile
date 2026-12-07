# VERSION VOLONTAIREMENT VULNERABLE (commit 1) : image complète, Flask ancien,
# serveur de dev, exécution en root.
FROM python:3.9

ARG GIT_SHA=unknown
ENV GIT_SHA=${GIT_SHA}

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .

EXPOSE 8000
CMD ["flask", "--app", "app", "run", "--host=0.0.0.0", "--port=8000"]
