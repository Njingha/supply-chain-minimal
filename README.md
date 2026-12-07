# Supply chain sécurisée minimale : build, scan, sign, verify

Série DevSecOps en deux parties. **Partie 1** : une image de conteneur n'est publiée que si elle passe un scan de vulnérabilités, puis elle est signée sans clé privée et vérifiable par n'importe qui. **Partie 2** : un cluster Kubernetes refuse de lancer toute image qui ne porte pas cette signature.

## 1. Cahier des charges

### Objectif

Garantir qu'une image publiée sur le registry :

1. a été scannée et ne contient pas de vulnérabilité HIGH ou CRITICAL corrigeable ;
2. a été produite par le workflow CI de ce dépôt, sur la branche `main` ;
3. correspond à un commit précis.

### Contraintes

| Contrainte | Choix |
|---|---|
| Coût nul | GitHub Actions et GHCR (gratuits pour un dépôt public), Sigstore public |
| Aucune clé privée à gérer | Signature Cosign **keyless** (identité OIDC de GitHub Actions) |
| Aucun outil local obligatoire | Tout tourne en CI ; cosign en local uniquement pour la démonstration |
| Chaîne elle-même maîtrisée | Actions GitHub épinglées par SHA de commit |

### Critères de réussite

1. Version vulnérable : CI bloquée à l'étape Trivy, aucune image publiée.
2. Version corrigée : CI verte, image publiée et signée, entrée dans le journal Rekor.
3. `cosign verify` réussit sur l'image signée, avec une identité stricte.
4. `cosign verify` échoue sur une image non signée.
5. `/version` renvoie le SHA du commit buildé.

### Hors périmètre

Déploiement Kubernetes et contrôle d'admission (partie 2), Terraform, cloud payant, DAST.

## 2. Architecture

```
 git push (main)
       |
       v
 [GitHub Actions : job build-scan-sign]
       |
       |-- build de l'image (sans push), GIT_SHA injecté
       |
       |-- scan Trivy (HIGH, CRITICAL, correctif disponible)
       |        |
       |        +-- vulnérabilité trouvée --> échec, RIEN n'est publié
       |
       |-- push sur GHCR --> digest sha256:...
       |
       |-- cosign sign <image>@<digest>
       |        |-- jeton OIDC GitHub --> Fulcio : certificat éphémère (quelques minutes)
       |        +-- signature inscrite dans Rekor (journal public)
       v
 [job verify]
       +-- cosign verify : identité = supply-chain.yml de ce dépôt sur main,
                           émetteur = token.actions.githubusercontent.com
```

| Composant | Rôle |
|---|---|
| GitHub Actions | Exécute le pipeline, fournit l'identité OIDC du workflow |
| Trivy | Scanne paquets système et bibliothèques Python de l'image |
| GHCR (`ghcr.io`) | Registry qui stocke l'image et sa signature |
| Fulcio (Sigstore) | Délivre un certificat de courte durée lié à l'identité du workflow |
| Rekor (Sigstore) | Journal public et infalsifiable des signatures |
| Cosign | Signe et vérifie l'image |

### Choix de conception

- **Scanner avant de publier** : l'image est construite en local sur le runner, scannée, puis c'est exactement cette image qui est poussée. Pas de second build entre le scan et le push.
- **Signer le digest, pas le tag** : un tag peut être déplacé vers une autre image ; le digest est calculé à partir du contenu.
- **Keyless** : pas de clé privée à stocker, donc rien à voler. La confiance repose sur l'identité du workflow, attestée par GitHub.
- **Identité exacte** : la vérification n'accepte que `supply-chain.yml` de ce dépôt sur `refs/heads/main`. Une image signée par un autre dépôt, un autre workflow ou une autre branche est refusée.
- **Permissions minimales** : `contents: read`, `packages: write`, `id-token: write` pour le job de signature, lecture seule pour le job de vérification.
- **Actions épinglées par SHA** : un tag d'action peut être déplacé ; les SHA ont été vérifiés contre les tags officiels.

## 3. Réalisation

### Application

API Flask minimale : `GET /health` renvoie `{"status": "ok"}`, `GET /version` renvoie `{"commit": "<SHA>"}`. Le SHA est injecté au build (`ARG`/`ENV GIT_SHA`).

### Déroulé

| Run | Commit | Changement | Résultat |
|---|---|---|---|
| [#1](https://github.com/Njingha/supply-chain-minimal/actions/runs/47834502630) | `d56c8f8` | Version volontairement vulnérable : `python:3.9` complète, Flask 2.2.2, serveur de dev, root | Bloqué à Trivy, rien publié |
| #2 | `a79b8e1` | `python:3.12-slim`, Flask 3.1.3, Werkzeug 3.1.9, gunicorn 27.0.1, utilisateur non-root | Encore bloqué : **7 HIGH** dans les paquets Debian 13.8 de l'image de base |
| [#3](https://github.com/Njingha/supply-chain-minimal/actions/runs/47837674892) | `4fedae0` | `apt-get upgrade` au build pour appliquer les correctifs Debian | Trivy OK. Tentative 1 : push refusé (`denied`). Tentative 2 : **succès complet** |

![Run 2 : 7 HIGH](docs/02-run2-7-high.png)

Le run #2 est le plus instructif : une image de base récente et allégée n'est pas pour autant exempte de vulnérabilités. Elle est figée à sa date de construction, et les correctifs publiés ensuite doivent être appliqués.

### Incident non expliqué

À la tentative 1 du run #3, GHCR a refusé l'écriture (`error from registry: denied`) alors que le dépôt avait bien les droits sur le package (rôle Admin). Les couches de l'image ont été envoyées, mais l'image n'a reçu ni tag ni signature. La tentative 2, sans aucune modification, a réussi. La cause n'a pas été identifiée.

Effet secondaire utile : cette image orpheline (`sha256:1f013cb1…`), produite par le propre workflow du dépôt mais jamais signée, sert de cas de test négatif.

## 4. Conclusion et preuves

| Critère | Preuve | Résultat |
|---|---|---|
| 1. Image vulnérable bloquée | Run #1 : échec à l'étape Trivy, étapes push et signature ignorées.<br>![Trivy bloque](docs/01-trivy-rouge.png) | ✅ |
| 2. Image corrigée publiée et signée | Run #3 vert : build, scan, push, signature et vérification réussis.<br>![CI verte](docs/03-ci-verte.png) | ✅ |
| 3. Vérification OK, identité stricte | Job `verify` en CI, et `cosign verify` en local (v3.1.5).<br>![verify OK](docs/04-cosign-verify-ok.png) | ✅ |
| 4. Image non signée refusée | `Error: no signatures found` sur `sha256:1f013cb1…`.<br>![verify KO](docs/05-cosign-verify-ko.png) | ✅ |
| 5. Image liée au commit | `{"commit":"4fedae02f5eb32858da161b6ac0bc1cf531d08db"}`.<br>![version](docs/06-version.png) | ✅ |

Image signée : `ghcr.io/njingha/supply-chain-minimal@sha256:9afa239b83b07dc2d94920f2ae97a5b8ef420ad31aa9ef4a7da3f27122aafbb6`

### Vérifier soi-même

Avec [cosign](https://github.com/sigstore/cosign/releases) v3 :

```bash
cosign verify \
  --certificate-identity 'https://github.com/Njingha/supply-chain-minimal/.github/workflows/supply-chain.yml@refs/heads/main' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/njingha/supply-chain-minimal@sha256:9afa239b83b07dc2d94920f2ae97a5b8ef420ad31aa9ef4a7da3f27122aafbb6
```

En remplaçant le digest par `sha256:1f013cb1ea468b6cd9b63a172893491b197336b6762e4f4fe77de378b0c72228`, la commande échoue.

### Limites

- **Une signature prouve l'origine et l'intégrité, pas la sécurité.** Une personne capable de pousser sur `main` obtiendrait une image signée tout à fait valide. La protection se joue en amont : 2FA, protection de branche, revue.
- **Le scan est une photo.** Une CVE publiée après le build n'est pas détectée sans nouveau scan.
- **`ignore-unfixed`** laisse passer les vulnérabilités sans correctif disponible.
- **Build peu reproductible** : `apt-get upgrade` fait varier l'image d'un build à l'autre (les deux tentatives du run #3 ont produit des digests différents). Alternative : épingler l'image de base par digest et la mettre à jour avec Dependabot ou Renovate.
- **Dépendances indirectes non épinglées** (Jinja2, Click, etc.) et pas de vérification par hash à l'installation.
- **Format de signature** : GHCR ne prend pas en charge l'API OCI « referrers » ; Cosign v3 a stocké la signature sous un tag `sha256-<digest>` (ancien format).
- **Rien n'empêche, à ce stade, de déployer une image non signée** : c'est l'objet de la partie 2.

## 5. Partie 2 : refuser les images non signées au déploiement

### Objectif

La partie 1 produit une signature, mais rien n'oblige à la vérifier. La partie 2 place cette vérification à l'entrée d'un cluster Kubernetes : un pod dont l'image n'est pas signée par le workflow de ce dépôt est rejeté avant même d'être créé.

### Architecture

```
 kubectl run / Deployment (namespace "demo")
       |
       v
 API server Kubernetes
       |
       v
 webhook d'admission Kyverno  -- règle require-signed-images
       |
       |-- lit la signature sur GHCR, vérifie le certificat (Fulcio) et l'entrée Rekor
       |-- identité exigée : supply-chain.yml de ce dépôt sur main, émetteur GitHub Actions
       |
       +-- OK    --> tag remplacé par le digest vérifié, pod créé
       +-- KO    --> requête refusée, rien n'est créé
```

| Composant | Version | Rôle |
|---|---|---|
| kind | v0.33.0 | Cluster Kubernetes local (v1.37) dans Docker, gratuit |
| Kyverno | v1.20.0 | Contrôleur d'admission qui applique la règle |
| `ImageValidatingPolicy` | `policies.kyverno.io/v1` | Nouvelle API de Kyverno dédiée à la vérification d'images |

Fichiers : [k8s/namespace.yaml](k8s/namespace.yaml) et [k8s/policy-signed-images.yaml](k8s/policy-signed-images.yaml).

### Choix de conception

- **Même identité que la partie 1** : le cluster applique exactement la vérification de `cosign verify`, rien de plus permissif.
- **Toutes les images du namespace** (`glob: "*"`) : une image publique comme `nginx` est refusée elle aussi, puisqu'elle n'est pas signée par ce workflow.
- **`mutateDigest`** : un pod demandé par tag est réécrit avec le digest vérifié. Si le tag est déplacé ensuite, les nouveaux pods ne changent pas d'image sans contrôle.
- **`failurePolicy: Fail`** : si Kyverno ne peut pas vérifier (registry ou Rekor injoignable), il refuse au lieu de laisser passer.
- **Portée limitée au namespace `demo`** (label `supply-chain/enforce`) : appliquée à tout le cluster, une règle aussi stricte bloquerait les composants système.
- **Outils vérifiés avant usage** : empreinte SHA-256 de kind contrôlée, et manifeste Kyverno vérifié avec cosign (`Verified OK`, identité `release-publish.yaml@refs/tags/v1.20.0` du dépôt officiel). La même logique que la partie 1, appliquée à ses propres outils.

### Résultats

| Test | Image | Résultat |
|---|---|---|
| 1 | Image signée (`sha256:9afa239b…`) | ✅ Acceptée, pod `Running` |
| 2 | Image du dépôt **non signée** (`sha256:1f013cb1…`) | ⛔ Refusée : `no signatures found` |
| 3 | `nginx:latest` | ⛔ Refusée : `no signatures found` |
| 4 | Image signée appelée par son **tag** | ✅ Acceptée, digest `@sha256:9afa239b…` ajouté par Kyverno |

![Kyverno refuse les images non signées](docs/07-kyverno-demo.png)

Le risque identifié avant de commencer est levé : Kyverno lit correctement la signature produite par Cosign v3 et stockée sur GHCR.

### Reproduire

Prérequis : Docker, `kubectl`, [kind](https://github.com/kubernetes-sigs/kind/releases).

```bash
kind create cluster --name supply-chain
kubectl create -f https://github.com/kyverno/kyverno/releases/download/v1.20.0/install.yaml
kubectl -n kyverno wait --for=condition=Available deployment --all --timeout=300s
kubectl apply -f k8s/namespace.yaml -f k8s/policy-signed-images.yaml

img=ghcr.io/njingha/supply-chain-minimal
kubectl -n demo run signee --image=$img@sha256:9afa239b83b07dc2d94920f2ae97a5b8ef420ad31aa9ef4a7da3f27122aafbb6   # accepté
kubectl -n demo run non-signee --image=$img@sha256:1f013cb1ea468b6cd9b63a172893491b197336b6762e4f4fe77de378b0c72228   # refusé
```

### Limites

- **Seul le namespace `demo` est protégé.** Un pod lancé ailleurs n'est pas contrôlé.
- **Kyverno est un point de contrôle unique** : un compte administrateur du cluster peut supprimer la règle ou le webhook.
- **La règle n'accepte qu'un seul signataire.** En production, il faudrait aussi autoriser les signatures des éditeurs d'images de confiance.
- **Démonstration locale** : le cluster kind n'est pas rejoué automatiquement en CI.
- **La vérification a lieu à la création du pod.** Une signature n'expire pas, et une image signée qui se révèle vulnérable plus tard reste acceptée.
