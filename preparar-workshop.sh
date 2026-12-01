#!/usr/bin/env bash
set -euo pipefail
unset GOOGLE_CLOUD_QUOTA_PROJECT

# Mostrar um único relatório, inclusive quando a execução parar cedo
PROJECT_STATUS="NÃO EXECUTADO"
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

confirmar() {
  local resposta
  read -r -p "$1 [s/N] " resposta && [[ "${resposta,,}" =~ ^(s|sim)$ ]]
}

ler_id_projeto() {
  if ! read -r -p "$1: " PROJECT_ID ||
    [[ ! "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; then
    echo "Informe um ID de projeto válido." >&2
    exit 2
  fi
}

confirmar_bid() {
  echo "Conta de faturamento (BID): ${1#billingAccounts/}"
  if ! confirmar "Esta conta de faturamento (BID) tem os créditos do Google for Startups?"; then
    echo "Confirme a conta com os créditos antes de continuar." >&2
    exit 1
  fi
}

printf '1) Criar um projeto novo\n2) Usar um projeto existente\n'
read -r -p "Escolha [1/2]: " PROJECT_MODE || exit 2
case "$PROJECT_MODE" in
  1) ;;
  2)
    PROJECT_STATUS="FALHA"
    ler_id_projeto "ID do projeto existente"
    echo "Projeto selecionado: $PROJECT_ID"
    if ! confirmar "Este projeto está 100% dedicado ao workshop, sem workloads nem informações sensíveis?"; then
      PROJECT_STATUS="NÃO EXECUTADO"
      if ! confirmar "Quer criar um projeto novo para o workshop?"; then
        echo "Preparo cancelado."
        exit 0
      fi
      PROJECT_MODE=1
    fi
    ;;
  *) echo "Escolha 1 ou 2." >&2; exit 2 ;;
esac

NEW_BILLING_ACCOUNT=""
if [[ "$PROJECT_MODE" == 1 ]]; then
  PROJECT_STATUS="FALHA"
  ler_id_projeto "ID do novo projeto"
  CREATE_ARGS=(--quiet)
  echo "Local do projeto: folders/ID, organizations/ID ou Enter se não houver."
  read -r -p "Pasta ou organização: " PARENT || exit 2
  case "$PARENT" in
    "")
      ;;
    folders/* | organizations/*)
      if [[ ! "${PARENT#*/}" =~ ^[0-9]+$ ]]; then
        echo "Informe o ID numérico da pasta ou organização." >&2
        exit 2
      fi
      case "$PARENT" in
        folders/*) CREATE_ARGS+=(--folder="${PARENT#*/}") ;;
        organizations/*) CREATE_ARGS+=(--organization="${PARENT#*/}") ;;
      esac
      ;;
    *) echo "Use folders/ID ou organizations/ID." >&2; exit 2 ;;
  esac

  PROJECT_STATUS="NÃO EXECUTADO"
  BILLING_STATUS="FALHA"
  echo "Contas de faturamento ativas disponíveis:"
  ACCOUNTS=$(gcloud billing accounts list --filter='open=true' \
    --format='table(name.basename():label=BID,displayName:label=CONTA)' --quiet) || {
    echo "Não foi possível listar as contas de faturamento." >&2
    exit 1
  }
  if [[ -z "$ACCOUNTS" ]]; then
    echo "Nenhuma conta de faturamento ativa está disponível." >&2
    exit 1
  fi
  printf '%s\n' "$ACCOUNTS"
  if ! read -r -p "Qual conta de faturamento deseja usar? Informe o BID: " BID ||
    [[ ! "${BID^^}" =~ ^[A-Z0-9]{6}(-[A-Z0-9]{6}){2}$ ]]; then
    echo "Informe um BID válido." >&2
    exit 2
  fi
  NEW_BILLING_ACCOUNT="billingAccounts/${BID^^}"
  ACCOUNT_OPEN=$(gcloud billing accounts describe "$NEW_BILLING_ACCOUNT" \
    --format='value(open)' --quiet) || exit 1
  if [[ "${ACCOUNT_OPEN,,}" != true ]]; then
    echo "A conta de faturamento selecionada precisa estar ativa." >&2
    exit 1
  fi
  confirmar_bid "$NEW_BILLING_ACCOUNT"
  BILLING_STATUS="NÃO EXECUTADO"
  PROJECT_STATUS="FALHA"
  gcloud projects create "$PROJECT_ID" "${CREATE_ARGS[@]}" || exit 1
fi

PROJECT=$(gcloud projects describe "$PROJECT_ID" \
  --format='value(lifecycleState,projectNumber)' --quiet) || {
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
if [[ -n "$NEW_BILLING_ACCOUNT" ]]; then
  gcloud billing projects link "$PROJECT_ID" \
    --billing-account="${NEW_BILLING_ACCOUNT#billingAccounts/}" --quiet || {
    echo "O projeto foi criado. Confira a permissão para vincular o BID." >&2
    exit 1
  }
fi
BILLING=$(gcloud billing projects describe "$PROJECT_ID" \
  --format='value(billingEnabled,billingAccountName)' --quiet) || {
  echo "Confira seu acesso ao faturamento." >&2
  exit 1
}
read -r BILLING_ENABLED BILLING_ACCOUNT <<< "$BILLING"
if [[ "${BILLING_ENABLED,,}" != true || -z "$BILLING_ACCOUNT" ]]; then
  echo "Vincule uma conta de faturamento ativa ao projeto." >&2
  exit 1
fi
if [[ -z "$NEW_BILLING_ACCOUNT" ]]; then
  confirmar_bid "$BILLING_ACCOUNT"
elif [[ "$BILLING_ACCOUNT" != "$NEW_BILLING_ACCOUNT" ]]; then
  echo "A conta vinculada é diferente da conta selecionada." >&2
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
  if ! budgets=$(gcloud billing budgets list "${account[@]}" "${filtro[@]}"); then
    if [[ -z "$NEW_BILLING_ACCOUNT" ]]; then return 1; fi
    echo "Projeto recém-criado. Vou tentar consultar o orçamento de novo em 30 segundos." >&2
    sleep 30 || return 1
    budgets=$(gcloud billing budgets list "${account[@]}" "${filtro[@]}") || return 1
  fi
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

# Conceder e conferir o acesso da Dojima no projeto do workshop
IAM_STATUS="FALHA"
TAKA_MEMBER="user:taka@dojima.cloud"
JOAO_MEMBER="user:joao@dojima.cloud"
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="$TAKA_MEMBER" --role=roles/admin --condition=None \
  --quiet >/dev/null || {
  echo "Não foi possível conceder Admin a ${TAKA_MEMBER#user:}." >&2
  exit 1
}
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="$JOAO_MEMBER" --role=roles/admin --condition=None \
  --quiet >/dev/null || {
  echo "Não foi possível conceder Admin a ${JOAO_MEMBER#user:}." >&2
  exit 1
}
if ! gcloud projects get-iam-policy "$PROJECT_ID" --format=json |
  jq -e --arg taka "$TAKA_MEMBER" --arg joao "$JOAO_MEMBER" '
    [.bindings[] | select(.role == "roles/admin" and .condition == null) | .members[]]
    | index($taka) != null and index($joao) != null
  ' >/dev/null; then
  echo "O vínculo direto de Admin para Taka e João não foi confirmado." >&2
  exit 1
fi
IAM_STATUS="OK"
exit "$STATUS"
