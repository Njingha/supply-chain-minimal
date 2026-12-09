# Supply chain sécurisée minimale : build, scan, sign, verify

Série DevSecOps en trois parties. **Partie 1** : une image de conteneur n'est publiée que si elle passe un scan de vulnérabilités, puis elle est signée sans clé privée et vérifiable par n'importe qui. **Partie 2** : un cluster Kubernetes refuse de lancer toute image qui ne porte pas cette signature. **Partie 3** : cette règle s'applique partout par défaut, et personne en dehors de l'équipe sécurité ne peut la contourner.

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
- **Portée limitée au namespace `demo`** (label `supply-chain/enforce`) : appliquée à tout le cluster, une règle aussi stricte bloquerait les composants système. *Remplacé en partie 3 par une exclusion des seuls namespaces système.*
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

- **Seul le namespace `demo` est protégé.** Un pod lancé ailleurs n'est pas contrôlé. *Levé en partie 3.*
- **Kyverno est un point de contrôle unique** : un compte administrateur du cluster peut supprimer la règle ou le webhook. *Réduit en partie 3 (RBAC et VAP), pas supprimé.*
- **La règle n'accepte qu'un seul signataire.** En production, il faudrait aussi autoriser les signatures des éditeurs d'images de confiance.
- **Démonstration locale** : le cluster kind n'est pas rejoué automatiquement en CI.
- **La vérification a lieu à la création du pod.** Une signature n'expire pas, et une image signée qui se révèle vulnérable plus tard reste acceptée.

## 6. Partie 3 : enforcement par défaut et protection de la règle

### Objectif

La partie 2 avait deux trous : la règle ne s'appliquait qu'aux namespaces portant un label, et n'importe quel administrateur pouvait la supprimer. La partie 3 vise :

1. une image non signée refusée **dans tous les namespaces**, sauf une liste fermée de namespaces système ;
2. seul le groupe `platform-sec` peut modifier les policies, les PolicyExceptions, les webhooks et les namespaces ;
3. une deuxième barrière, **indépendante de Kyverno**, qui protège la règle elle-même ;
4. une démonstration rejouable par script, et des limites écrites noir sur blanc.

### Architecture : trois barrières

```
 requête kubectl
       |
       v
 [1] RBAC (Role-Based Access Control)          qui a le droit de faire quoi ?
       |   alice (devs) : rôle `edit` dans team-a seulement
       |   carol (platform-sec) : écriture sur policies, exceptions, webhooks, namespaces
       v
 [2] VAP (ValidatingAdmissionPolicy)           évaluée en CEL par l'API server, sans Kyverno
       |   création, modification, suppression des policies Kyverno, des PolicyExceptions
       |   et des CRD Kyverno : réservées à platform-sec, même si le RBAC est trop large
       v
 [3] Kyverno (webhook d'admission)             l'image est-elle signée par notre CI ?
       |   tous les namespaces sauf kube-system, kube-public, kube-node-lease,
       |   kyverno, local-path-storage
       v
 objet créé
```

| Barrière | Fichier | Ce qu'elle arrête |
|---|---|---|
| RBAC (Role-Based Access Control) | [k8s/rbac/](k8s/rbac/) | un dev qui veut supprimer la policy, créer une exception, un namespace ou toucher au webhook |
| VAP (ValidatingAdmissionPolicy) | [k8s/vap/protect-policies.yaml](k8s/vap/protect-policies.yaml) | un compte à qui l'on a donné par erreur trop de droits sur Kyverno |
| Kyverno | [k8s/policy-signed-images.yaml](k8s/policy-signed-images.yaml) | une image non signée, quel que soit l'auteur de la requête |

### Choix de conception

- **Exclusion par nom, pas par label.** Le sélecteur porte sur `kubernetes.io/metadata.name`, que l'API server force à la valeur du nom du namespace. Un label posé à la main pourrait être retiré par quiconque a le droit de modifier le namespace, et le RBAC ne sait pas autoriser « modifier un namespace sauf ses labels ».
- **`local-path-storage` exclu** : propre à kind, il provisionne les volumes. Sans exclusion, aucun volume ne pourrait plus être créé.
- **`edit` pour les devs, jamais `admin`.** Kyverno agrège au rôle `admin` (et non à `edit`) le droit de créer des PolicyExceptions et des policies namespacées. Vérifié dans le manifeste d'installation de Kyverno v1.20.0, puis sur le cluster avec `kubectl auth can-i --list` : `edit` n'a que la lecture sur les ressources Kyverno.
- **PolicyExceptions désactivées ET réservées.** Kyverno 1.20 sert deux API d'exceptions (`kyverno.io` et `policies.kyverno.io`). Elles sont désactivées par défaut (`--enablePolicyException=false`) : une exception créée par le compte admin et visant exactement la policy n'a pas empêché le refus. En plus, le RBAC et la VAP réservent leur création à `platform-sec` : si quelqu'un réactive le drapeau un jour, aucune exception ne pourra déjà exister.
- **La VAP protège aussi les CRD Kyverno.** Supprimer la CRD `imagevalidatingpolicies.policies.kyverno.io` efface toutes les policies d'un coup, sans que chacune passe par l'admission.
- **Exemptions de la VAP par nom exact** : les quatre comptes de service de Kyverno, et le `namespace-controller` (sinon un namespace contenant une PolicyException resterait bloqué en `Terminating`).
- **Le compte admin quotidien n'est pas exempté.** kubeadm place `kubernetes-admin` dans le groupe `kubeadm:cluster-admins`, lié à `cluster-admin`, et non dans `system:masters`. Pour modifier une policy, l'admin doit agir explicitement en tant que `platform-sec` (`--as=... --as-group=platform-sec`) : un geste délibéré, visible dans l'audit, à la manière de `sudo`. Seul `system:masters` (fichier `super-admin.conf`, présent uniquement sur le nœud) est exempté : c'est le vrai compte bris de glace.
- **Tests destructifs en `--dry-run=server`** : la requête traverse toute la chaîne d'admission, mais si une barrière était défaillante, rien ne serait réellement supprimé.

### Résultats

Le script [tests/rbac.ps1](tests/rbac.ps1) joue chaque scénario et vérifie non seulement que la requête est refusée, mais **par quelle barrière** : un refus par la mauvaise barrière cacherait un trou.

| Qui | Action | Attendu | Barrière |
|---|---|---|---|
| alice (devs) | Image signée dans `team-a` | Accepté | |
| alice | Image non signée dans `team-a` | Refusé | Kyverno |
| alice | Créer un namespace | Refusé | RBAC |
| alice | Supprimer la policy | Refusé | RBAC |
| alice | Créer une PolicyException | Refusé | RBAC |
| alice | Modifier le webhook Kyverno | Refusé | RBAC |
| alice | Usurper un ServiceAccount de `team-a` | Accepté (droit de `edit`, voir limites) | |
| ServiceAccount `team-a:default` | Supprimer la policy | Refusé | RBAC |
| carol (platform-sec) | Modifier la policy | Accepté | |
| bob (RBAC volontairement trop large) | Supprimer la policy | Refusé | VAP |
| bob | Supprimer la CRD des policies | Refusé | VAP |
| bob | Créer une PolicyException | Refusé | VAP |
| admin (cluster-admin) | Image non signée dans `test-bypass` | Refusé | Kyverno |
| admin | Modifier la policy sans se déclarer `platform-sec` | Refusé | VAP |
| admin | Modifier la policy en tant que `platform-sec` | Accepté | |

![Sortie du script de tests](docs/08-rbac-tests.png)

### Reproduire

Après la section « Reproduire » de la partie 2 (cluster kind et Kyverno installés). L'ordre compte : la policy doit être appliquée **avant** la VAP, sinon le compte admin devra le faire en tant que `platform-sec`.

```powershell
kubectl apply -f k8s/namespace.yaml -f k8s/policy-signed-images.yaml
kubectl apply -f k8s/rbac/
kubectl apply -f k8s/vap/ -f tests/bob-rbac-trop-large.yaml
powershell -ExecutionPolicy Bypass -File tests\rbac.ps1
```

`tests/bob-rbac-trop-large.yaml` est une fixture de test : elle donne volontairement trop de droits à `bob`. Ne pas l'appliquer ailleurs que sur un cluster de démonstration.

### Limites connues

- **`system:masters` contourne le RBAC.** Le compte bris de glace (`super-admin.conf`) ne doit servir qu'en urgence. Il reste soumis à Kyverno, mais il peut supprimer la policy, la VAP ou Kyverno.
- **`cluster-admin` n'est pas arrêté, seulement freiné.** Il peut usurper `platform-sec`, ou supprimer le binding de la VAP. La VAP protège contre l'erreur et le RBAC mal dosé, pas contre un administrateur malveillant ou un kubeconfig admin volé. La vraie parade : pas de compte `cluster-admin` au quotidien, des comptes nominatifs via OIDC (OpenID Connect).
- **Webhooks et VAP protégés uniquement par le RBAC.** Kubernetes n'envoie pas à l'admission les requêtes qui portent sur les `ValidatingWebhookConfiguration`, `MutatingWebhookConfiguration`, `ValidatingAdmissionPolicy` et leurs bindings : sinon un webhook ou une VAP défaillants pourraient empêcher leur propre réparation.
- **Usurpation de ServiceAccount par les devs.** Le rôle intégré `edit` permet d'usurper tout ServiceAccount de son namespace, d'en générer le jeton ou de lancer un pod sous son identité. Règle à tenir : aucun droit cluster, ni aucun droit sur Kyverno, pour un ServiceAccount d'un namespace de dev.
- **Namespaces exclus non contrôlés.** Un pod lancé dans `kube-system` ou `kyverno` n'est pas vérifié. Seul le RBAC empêche les devs d'y écrire.
- **Pods statiques et accès direct au nœud** (`crictl`, manifestes dans `/etc/kubernetes/manifests`) échappent à l'admission. Parade : aucun accès aux nœuds, ce qui est le cas sur un Kubernetes managé.
- **Fail closed.** `failurePolicy: Fail` avec Kyverno à un seul réplica : si Kyverno tombe, plus aucun pod ne démarre hors des namespaces exclus. Choix assumé ; en production, plusieurs réplicas et un PodDisruptionBudget.
- **Les PolicyExceptions dépendent d'un drapeau.** Quiconque peut modifier le déploiement de Kyverno peut réactiver les exceptions. Le RBAC et la VAP empêchent alors leur création, mais le drapeau lui-même n'est protégé que par le RBAC sur le namespace `kyverno`.
- **La règle vise les pods, pas les contrôleurs.** Un Deployment avec une image non signée est accepté, puis ses pods sont refusés : l'erreur n'apparaît que dans les événements du ReplicaSet.
- **Héritées des parties 1 et 2** : la signature atteste un scan valide au moment du build, pas face aux CVE (Common Vulnerabilities and Exposures) publiées depuis ; `apt-get upgrade` rend le build non reproductible ; les pods déjà en cours d'exécution ne sont pas revérifiés.
