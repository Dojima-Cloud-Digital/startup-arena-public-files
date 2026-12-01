#!/usr/bin/env bash
set -euo pipefail
unset GOOGLE_CLOUD_QUOTA_PROJECT

# Mostrar um único relatório, inclusive quando a execução parar cedo
PROJECT_STATUS="FALHA"
BUDGET_STATUS="NÃO EXECUTADO"
IAM_STATUS="NÃO EXECUTADO"
BILLING_STATUS="NÃO EXECUTADO"

linha_relatorio() {
  local titulo=$1 estado=$2 cor="" reset=""
  if [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR+x}" ]]; then
    case "$estado" in
      OK) cor=$'\033[32m' ;;
      FALHA) cor=$'\033[31m' ;;
    esac
    if [[ -n "$cor" ]]; then reset=$'\033[0m'; fi
  fi
  printf '%s: %s%s%s\n' "$titulo" "$cor" "$estado" "$reset"
}

relatorio() {
  printf '\nRelatório do preparo\n'
  linha_relatorio "Projeto" "$PROJECT_STATUS"
  linha_relatorio "Orçamento" "$BUDGET_STATUS"
  linha_relatorio "Permissões" "$IAM_STATUS"
  linha_relatorio "Conta de faturamento (BID)" "$BILLING_STATUS"
}
trap relatorio EXIT

if ! read -r -p "ID do projeto criado pelo cliente: " PROJECT_ID ||
  [[ ! "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; then
  echo "Informe um ID de projeto válido." >&2
  exit 2
fi

# Conferir o projeto e o faturamento vinculados pelo cliente
PROJECT=$(gcloud projects describe "$PROJECT_ID" \
  --format='value(lifecycleState,projectNumber)') || {
  echo "Confira o ID e o acesso ao projeto." >&2
  exit 1
}
read -r PROJECT_STATE PROJECT_NUMBER <<< "$PROJECT"
if [[ "$PROJECT_STATE" != ACTIVE || -z "$PROJECT_NUMBER" ]]; then
  echo "O projeto precisa estar ativo." >&2
  exit 1
fi
PROJECT_STATUS="OK"

BILLING_STATUS="FALHA"
BILLING=$(gcloud billing projects describe "$PROJECT_ID" \
  --format='value(billingEnabled,billingAccountName)') || {
  echo "Faturamento: FALHA. Confira seu acesso ao faturamento." >&2
  exit 1
}
read -r BILLING_ENABLED BILLING_ACCOUNT <<< "$BILLING"
if [[ "${BILLING_ENABLED,,}" != true || -z "$BILLING_ACCOUNT" ]]; then
  echo "Faturamento: FALHA. Vincule uma conta ativa ao projeto." >&2
  exit 1
fi
echo "Conta de faturamento (BID): ${BILLING_ACCOUNT#billingAccounts/}"
if ! read -r -p \
  "Esta conta de faturamento (BID) tem os créditos do Google for Startups? [s/N] " CONFIRM_BID ||
  [[ ! "${CONFIRM_BID,,}" =~ ^(s|sim)$ ]]; then
  echo "Faturamento: FALHA. Confirme a conta com os créditos antes de continuar." >&2
  exit 1
fi

BILLING_STATUS="OK"

# Criar e verificar o orçamento sem bloquear a etapa de permissões
configurar_orcamento() {
  local name="Workshop - $PROJECT_ID" budgets budget
  local -a account=(--billing-account="$BILLING_ACCOUNT"
    --billing-project="$PROJECT_ID" --quiet --format=json)
  local -a filtro=(--filter="displayName='$name'")
  local -a config=(--display-name="$name"
    --filter-projects="projects/$PROJECT_NUMBER" --calendar-period=month
    --threshold-rule=percent=0.8 --threshold-rule=percent=0.9
    --threshold-rule=percent=1.0)

  gcloud services enable billingbudgets.googleapis.com \
    --project="$PROJECT_ID" --quiet >/dev/null || return 1
  budgets=$(gcloud billing budgets list "${account[@]}" "${filtro[@]}") || return 1
  if jq -e 'length == 0' <<< "$budgets" >/dev/null; then
    # R$ 55.501 = US$ 10.000 pela PTAX de venda de 30/11/2026 (5,5501).
    if ! budget=$(gcloud billing budgets create "${account[@]}" \
      "${config[@]}" --budget-amount=55501BRL 2>/dev/null); then
      budget=""  # Descarte uma resposta parcial antes de consultar de novo.
      budgets=$(gcloud billing budgets list "${account[@]}" "${filtro[@]}") || return 1
      if jq -e 'length == 0' <<< "$budgets" >/dev/null; then
        budget=$(gcloud billing budgets create "${account[@]}" \
          "${config[@]}" --budget-amount=10000USD) || return 1
      fi
    fi
    if [[ -n "$budget" ]]; then
      budgets=$(jq -c '[.]' <<< "$budget") || return 1
    fi
  fi

  jq -e --arg project "projects/$PROJECT_NUMBER" '
    select(length == 1) | .[0] |
    select(.budgetFilter.projects == [$project] and
      .budgetFilter.calendarPeriod == "MONTH" and
      (.thresholdRules | map(.thresholdPercent) | sort) == [0.8, 0.9, 1] and
      all(.thresholdRules[]; (.spendBasis // "CURRENT_SPEND") == "CURRENT_SPEND")) |
    .amount.specifiedAmount |
    select((.nanos // 0) == 0 and
      ((.currencyCode == "BRL" and (.units | tonumber) == 55501) or
       (.currencyCode == "USD" and (.units | tonumber) == 10000)))
  ' <<< "$budgets" >/dev/null
}

STATUS=0
if configurar_orcamento; then
  BUDGET_STATUS="OK"
else
  BUDGET_STATUS="FALHA"
  echo "Confira a configuração do orçamento em Faturamento." >&2
  STATUS=1
fi

# Conceder e conferir o acesso do Taka no projeto do workshop
IAM_STATUS="FALHA"
MEMBER="user:taka@dojima.cloud"
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="$MEMBER" --role=roles/admin --condition=None \
  --quiet >/dev/null || {
  echo "Não foi possível conceder Admin." >&2
  exit 1
}
if ! gcloud projects get-iam-policy "$PROJECT_ID" --format=json |
  jq -e --arg member "$MEMBER" '
    any(.bindings[]; .role == "roles/admin" and .condition == null
      and (.members | index($member)) != null)
  ' >/dev/null; then
  echo "O vínculo direto de Admin não foi confirmado." >&2
  exit 1
fi
IAM_STATUS="OK"
exit "$STATUS"
