# Image slim : moins de paquets, donc moins de surface d'attaque
FROM python:3.12-slim

# Correctifs Debian publiés après la construction de l'image de base
RUN apt-get update     && apt-get upgrade -y --no-install-recommends     && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .

# Compte sans privilèges : les fichiers de l'app restent à root, donc non modifiables
RUN useradd --create-home --uid 10001 appuser
USER 10001

# Déclaré à la fin : le SHA change à chaque commit sans invalider le cache des couches précédentes
ARG GIT_SHA=unknown
ENV GIT_SHA=${GIT_SHA}

EXPOSE 8000
CMD ["gunicorn", "--bind", "0.0.0.0:8000", "app:app"]
