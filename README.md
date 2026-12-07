# Supply chain sécurisée minimale : build, scan, sign, verify

## Objectif

Une petite API Flask dont l'image :

1. n'est publiée sur GHCR que si le scan Trivy passe ;
2. est signée en keyless avec Cosign (aucune clé privée à stocker) ;
3. peut être vérifiée par n'importe qui, avec une identité stricte.

Coût : 0 €. Tout tourne sur GitHub Actions.

## Flux

```
git push (main)
      |
      v
 build (sans push)
      |
      v
 scan Trivy (HIGH, CRITICAL, correctif disponible) -- échec --> STOP, rien n'est publié
      |
      v
 push GHCR --> digest sha256:...
      |
      v
 cosign sign (OIDC GitHub --> certificat éphémère Fulcio --> trace dans Rekor)
      |
      v
 cosign verify (job séparé)
```

Pourquoi signer le digest et pas le tag : un tag peut être déplacé vers une autre image, un digest désigne un contenu précis.

## Application

| Route | Réponse |
|---|---|
| `GET /health` | `{"status": "ok"}` |
| `GET /version` | `{"commit": "<SHA du commit buildé>"}` |

## Scénario avant / après

| | Commit 1 (vulnérable volontairement) | Commit 2 (corrigé) |
|---|---|---|
| Base | `python:3.9` | `python:3.12-slim` |
| Dépendances | Flask 2.2.2, Werkzeug 2.2.2 | Flask récent, gunicorn |
| Serveur | serveur de dev Flask | gunicorn |
| Utilisateur | root | non-root |
| Résultat attendu | CI rouge à l'étape Trivy, rien sur GHCR | CI verte, image publiée, signée, vérifiée |

## Vérifier soi-même

Prérequis : le binaire [cosign](https://github.com/sigstore/cosign) en version 3 (celle utilisée par la CI) et un package GHCR public.

L'identité exigée est exacte : seule une signature produite par `supply-chain.yml` sur la branche `main` est acceptée.

Remplacer `<owner>/<repo>` par le nom du dépôt (en minuscules pour l'image, avec la casse exacte de GitHub pour l'identité) et `<digest>` par la valeur `sha256:...` affichée dans les logs de la CI.

Les commandes sont écrites pour un shell bash.

### Image signée : la vérification doit réussir

```bash
cosign verify \
  --certificate-identity 'https://github.com/<owner>/<repo>/.github/workflows/supply-chain.yml@refs/heads/main' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/<owner>/<repo>@<digest>
```

### Image non signée : la vérification doit échouer

On pousse à la main une image différente (nécessite Docker et un token GitHub avec le droit `write:packages`). Elle doit être différente : une signature est liée au digest, donc re-taguer l'image signée resterait vérifiable.

```bash
docker login ghcr.io -u <owner>
docker pull alpine:latest
docker tag alpine:latest ghcr.io/<owner>/<repo>:unsigned
docker push ghcr.io/<owner>/<repo>:unsigned

cosign verify \
  --certificate-identity 'https://github.com/<owner>/<repo>/.github/workflows/supply-chain.yml@refs/heads/main' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/<owner>/<repo>:unsigned
```

### L'image correspond au commit

```bash
docker run --rm -d -p 8000:8000 --name demo ghcr.io/<owner>/<repo>@<digest>
curl http://localhost:8000/version
docker stop demo
```

## Captures

1. CI rouge à l'étape Trivy : à ajouter (`docs/01-ci-rouge-trivy.png`)
2. CI verte et signature : à ajouter (`docs/02-ci-verte-signature.png`)
3. `cosign verify` OK et KO : à ajouter (`docs/03-cosign-verify.png`)

## Limites

- Une signature prouve qui a produit l'image, pas qu'elle est exempte de vulnérabilités.
- Le scan reflète la base Trivy au moment du build. Une CVE publiée ensuite n'est pas détectée sans nouveau scan.
- `ignore-unfixed` laisse passer les vulnérabilités sans correctif disponible.
- Rien n'empêche encore de déployer une image non signée.

## Partie 2 à venir

Cluster kind et Kyverno pour refuser au déploiement les images non signées.
