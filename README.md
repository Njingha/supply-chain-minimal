# Supply chain sécurisée minimale : build, scan, sign, verify

Partie 1 d'une série DevSecOps. Une image de conteneur n'est publiée que si elle passe un scan de vulnérabilités, puis elle est signée sans clé privée et vérifiable par n'importe qui.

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
- **Rien n'empêche encore de déployer une image non signée** : c'est l'objet de la partie 2.

## Partie 2 à venir

Cluster local kind et Kyverno : refuser au déploiement toute image qui ne passe pas cette même vérification d'identité.
