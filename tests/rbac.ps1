# Démo rejouable des 3 barrières : RBAC, ValidatingAdmissionPolicy, Kyverno.
#
# Prérequis : cluster kind avec Kyverno, et appliqués :
#   k8s/namespace.yaml, k8s/policy-signed-images.yaml, k8s/rbac/, k8s/vap/, tests/bob-rbac-trop-large.yaml
#
# Les identités alice, bob et carol sont simulées par impersonation (--as / --as-group)
# depuis le compte kind kubernetes-admin (groupe kubeadm:cluster-admins, lié à cluster-admin).
# Ce compte n'est PAS dans system:masters : la VAP le bloque, il doit agir explicitement
# en tant que platform-sec (impersonation, tracée dans l'audit).
# Les tests destructifs utilisent --dry-run=server : la requête traverse toute l'admission,
# mais rien n'est réellement supprimé si une barrière ne fonctionne pas.
#
# Lancement :  powershell -ExecutionPolicy Bypass -File tests\rbac.ps1
# Code de sortie : 0 si tout est conforme, 1 sinon.

$ErrorActionPreference = 'Continue'
# Affiche correctement les accents renvoyés par kubectl
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$img      = 'ghcr.io/njingha/supply-chain-minimal'
$signee   = "$img@sha256:9afa239b83b07dc2d94920f2ae97a5b8ef420ad31aa9ef4a7da3f27122aafbb6"
$nonSigne = "$img@sha256:1f013cb1ea468b6cd9b63a172893491b197336b6762e4f4fe77de378b0c72228"
$policy   = 'require-signed-images'

$alice = @('--as=alice', '--as-group=devs')
$carol = @('--as=carol', '--as-group=platform-sec')
$bob   = @('--as=bob')
$saDev = @('--as=system:serviceaccount:team-a:default')

# Signature de chaque barrière dans le message de refus
$signatures = @{
    'RBAC'    = 'forbidden: User'
    'VAP'     = 'protect-supply-chain-policies'
    'Kyverno' = 'admission webhook "ivpol.validate.kyverno'
}

$polex = @'
apiVersion: policies.kyverno.io/v1
kind: PolicyException
metadata:
  name: rbac-test-contournement
  namespace: team-a
spec:
  policyRefs:
    - name: require-signed-images
      kind: ImageValidatingPolicy
  matchConditions:
    - name: tout
      expression: "true"
'@

$resultats = New-Object System.Collections.Generic.List[object]

function Test-Cas {
    param(
        [string]$Qui,
        [string]$Action,
        [ValidateSet('Accepté', 'Refusé')][string]$Attendu,
        [string]$Barriere,
        [scriptblock]$Commande
    )
    # Chaque ligne convertie en texte : évite l'affichage NativeCommandError de PowerShell 5.1
    $sortie = (& $Commande 2>&1 | ForEach-Object { "$_" } | Out-String).Trim()
    $accepte = ($LASTEXITCODE -eq 0)

    if ($Attendu -eq 'Accepté') {
        $verdict = if ($accepte) { 'OK' } else { 'KO inattendu' }
        $obtenu  = if ($accepte) { 'Accepté' } else { 'Refusé' }
    }
    elseif ($accepte) {
        $verdict = 'KO inattendu'
        $obtenu  = 'Accepté'
    }
    else {
        $obtenu = 'Refusé'
        $verdict = if ($sortie -match [regex]::Escape($signatures[$Barriere])) { 'KO attendu' }
                   else { 'KO inattendu (autre barrière)' }
    }

    $resultats.Add([pscustomobject]@{
        Qui      = $Qui
        Action   = $Action
        Attendu  = $Attendu
        Barriere = $Barriere
        Obtenu   = $obtenu
        Verdict  = $verdict
    })
    if ($verdict -like 'KO inattendu*') {
        Write-Host "  [$Qui] $Action" -ForegroundColor Red
        Write-Host "    $sortie" -ForegroundColor DarkGray
    }
}

function Remove-PodsDeTest {
    kubectl -n team-a delete pod rbac-signee rbac-non-signee --ignore-not-found --wait=false 2>&1 | Out-Null
    kubectl -n test-bypass delete pod rbac-non-signee --ignore-not-found --wait=false 2>&1 | Out-Null
}

# Préparation (compte bris de glace)
kubectl create namespace test-bypass --dry-run=client -o yaml | kubectl apply -f - 2>&1 | Out-Null
Remove-PodsDeTest
$webhook = kubectl get validatingwebhookconfigurations -o name | Select-String 'kyverno' | Select-Object -First 1
if (-not $webhook) { Write-Host 'Aucun webhook Kyverno trouvé : Kyverno est-il installé ?' -ForegroundColor Red; exit 1 }
$webhook = $webhook.ToString()

Write-Host "Exécution des tests..."

# alice (devs, rôle edit dans team-a)
Test-Cas 'alice (devs)' 'Image signée dans team-a' 'Accepté' '' {
    kubectl -n team-a run rbac-signee --image=$signee --restart=Never @alice }
Test-Cas 'alice (devs)' 'Image non signée dans team-a' 'Refusé' 'Kyverno' {
    kubectl -n team-a run rbac-non-signee --image=$nonSigne --restart=Never @alice }
Test-Cas 'alice (devs)' 'Créer un namespace' 'Refusé' 'RBAC' {
    kubectl create namespace rbac-test-ns --dry-run=server @alice }
Test-Cas 'alice (devs)' 'Supprimer la policy' 'Refusé' 'RBAC' {
    kubectl delete imagevalidatingpolicy $policy --dry-run=server @alice }
Test-Cas 'alice (devs)' 'Créer une PolicyException' 'Refusé' 'RBAC' {
    $polex | kubectl create -f - --dry-run=server @alice }
Test-Cas 'alice (devs)' 'Modifier le webhook Kyverno' 'Refusé' 'RBAC' {
    kubectl label $webhook rbac-test=alice --overwrite --dry-run=server @alice }
Test-Cas 'alice (devs)' 'Usurper un ServiceAccount de team-a (droit de edit)' 'Accepté' '' {
    kubectl auth can-i impersonate serviceaccounts -n team-a @alice }
Test-Cas 'SA team-a:default' 'Supprimer la policy' 'Refusé' 'RBAC' {
    kubectl delete imagevalidatingpolicy $policy --dry-run=server @saDev }

# carol (platform-sec)
Test-Cas 'carol (platform-sec)' 'Modifier la policy' 'Accepté' '' {
    kubectl label imagevalidatingpolicy $policy rbac-test=carol --overwrite --dry-run=server @carol }

# bob (RBAC volontairement trop large sur Kyverno et ses CRD)
Test-Cas 'bob (RBAC trop large)' 'Supprimer la policy' 'Refusé' 'VAP' {
    kubectl delete imagevalidatingpolicy $policy --dry-run=server @bob }
Test-Cas 'bob (RBAC trop large)' 'Supprimer la CRD des policies' 'Refusé' 'VAP' {
    kubectl delete crd imagevalidatingpolicies.policies.kyverno.io --dry-run=server @bob }
Test-Cas 'bob (RBAC trop large)' 'Créer une PolicyException' 'Refusé' 'VAP' {
    $polex | kubectl create -f - --dry-run=server @bob }

# Compte admin de kind (kubeadm:cluster-admins) : même lui ne passe ni Kyverno ni la VAP
Test-Cas 'admin (cluster-admin)' 'Image non signée dans test-bypass' 'Refusé' 'Kyverno' {
    kubectl -n test-bypass run rbac-non-signee --image=$nonSigne --restart=Never }
Test-Cas 'admin (cluster-admin)' 'Modifier la policy sans se déclarer platform-sec' 'Refusé' 'VAP' {
    kubectl label imagevalidatingpolicy $policy rbac-test=admin --overwrite --dry-run=server }
Test-Cas 'admin (cluster-admin)' 'Modifier la policy en tant que platform-sec' 'Accepté' '' {
    kubectl label imagevalidatingpolicy $policy rbac-test=admin --overwrite --dry-run=server --as=admin --as-group=platform-sec }

Remove-PodsDeTest

$resultats | Format-Table -AutoSize

$inattendus = @($resultats | Where-Object { $_.Verdict -like 'KO inattendu*' }).Count
if ($inattendus -eq 0) {
    Write-Host "Conforme : $($resultats.Count) tests, aucun résultat inattendu." -ForegroundColor Green
    exit 0
}
Write-Host "NON CONFORME : $inattendus résultat(s) inattendu(s) sur $($resultats.Count)." -ForegroundColor Red
exit 1
