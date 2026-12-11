#!/usr/bin/env bash

LIVE_NAME_DEFAULT_AGENT_RE='^(omp|maki|jcode|opencode)$'
LIVE_NAME_DEFAULT_SHELL_RE='^(bash|zsh|fish|sh|nu|dash|ksh|tcsh|pwsh)$'
LIVE_NAME_MAX_LEN=${LIVE_NAME_MAX_LEN-}
LIVE_NAME_AGENT_RE=${LIVE_NAME_AGENT_RE-}
LIVE_NAME_SHELL_RE=${LIVE_NAME_SHELL_RE-}
LIVE_NAME_HOST=${LIVE_NAME_HOST-}

naming_option() {
  local value=""
  if command -v tmux >/dev/null 2>&1; then
    value=$(tmux show-option -gqv "$1" 2>/dev/null) || value=""
  fi
  printf '%s' "${value:-$2}"
}

naming_init() {
  LIVE_NAME_MAX_LEN=${LIVE_NAME_MAX_LEN:-$(naming_option @live_name_max_len 20)}
  LIVE_NAME_AGENT_RE=${LIVE_NAME_AGENT_RE:-$(naming_option @live_name_agent_re "$LIVE_NAME_DEFAULT_AGENT_RE")}
  LIVE_NAME_SHELL_RE=${LIVE_NAME_SHELL_RE:-$(naming_option @live_name_shell_re "$LIVE_NAME_DEFAULT_SHELL_RE")}
  LIVE_NAME_HOST=${LIVE_NAME_HOST-}
}

shorten() {
  local text=$1 max=${LIVE_NAME_MAX_LEN:-20}
  if [ -z "$text" ]; then
    return 0
  fi
  if [ "${#text}" -gt "$max" ]; then
    printf '%s…' "${text:0:$max}"
  else
    printf '%s' "$text"
  fi
}

naming_unique_label() {
  local session=$1 window=$2 label=$3 candidate=$3 n=2 id name suffix max
  local -A taken=()
  max=${LIVE_NAME_MAX_LEN:-20}
  while IFS=$'\t' read -r id name; do
    [ -n "${id:-}" ] || continue
    [ "$id" = "$window" ] && continue
    taken["$name"]=1
  done <<< "$(tmux list-windows -t "$session" -F '#{window_id}	#{window_name}' 2>/dev/null)"
  while [ -n "${taken["$candidate"]:-}" ]; do
    suffix=$n
    candidate="${label:0:$((max - ${#suffix}))}$suffix"
    n=$((n + 1))
  done
  printf '%s' "$candidate"
}

naming_ssh_dest() {
  local -a argv
  local i=1 token
  read -ra argv <<< "$1"
  while [ "$i" -lt "${#argv[@]}" ]; do
    token=${argv[$i]}
    case $token in
      --)
        i=$((i + 1))
        break
        ;;
      -)
        i=$((i + 1))
        ;;
      -*)
        if [[ " -b -c -D -e -F -i -I -J -l -L -m -o -O -p -P -R -S -W -w " == *" $token "* ]]; then
          i=$((i + 2))
        else
          i=$((i + 1))
        fi
        ;;
      *)
        break
        ;;
    esac
  done
  [ "$i" -lt "${#argv[@]}" ] || return 1
  token=${argv[$i]}
  token=${token#*://}
  token=${token##*@}
  token=${token%%:*}
  [ -n "$token" ] || return 1
  printf '%s' "$token"
}

naming_compose_label() {
  local path=$1
  shift
  local -a argv=("$@")
  local i=0 j=0 project="" sub="" service="" token
  while [ "$i" -lt "${#argv[@]}" ]; do
    token=${argv[$i]}
    case $token in
      -p|--project-name)
        project=${argv[$((i + 1))]-}
        i=$((i + 2))
        continue
        ;;
      --project-name=*)
        project=${token#*=}
        i=$((i + 1))
        continue
        ;;
      -p?*)
        project=${token#-p}
        i=$((i + 1))
        continue
        ;;
      -f|--file|-H|--host|--env-file|--profile|--ansi|--progress)
        i=$((i + 2))
        continue
        ;;
      -*)
        i=$((i + 1))
        continue
        ;;
    esac
    sub=$token
    i=$((i + 1))
    break
  done
  j=$i
  while [ "$j" -lt "${#argv[@]}" ]; do
    token=${argv[$j]}
    case $token in
      -*)
        j=$((j + 1))
        continue
        ;;
    esac
    service=$token
    break
  done
  if [ -z "$project" ] && [ -n "$path" ]; then
    project=$(basename -- "$path")
  fi
  if [ -z "$service" ]; then
    service=$project
  fi
  if [ -z "$service" ]; then
    printf 'dc:%s' "${sub:-compose}"
    return 0
  fi
  printf 'dc:%s' "$service"
}

naming_logs_label() {
  local -a argv=("$@")
  local i=0 token name=""
  while [ "$i" -lt "${#argv[@]}" ]; do
    token=${argv[$i]}
    case $token in
      --tail|-n|--since|--until|--before)
        i=$((i + 2))
        continue
        ;;
      -*)
        i=$((i + 1))
        continue
        ;;
    esac
    name=$token
    break
  done
  [ -n "$name" ] || return 1
  printf 'logs:%s' "$name"
}

naming_plain_label() {
  local -a argv=("$@")
  local i=0 token name=""
  while [ "$i" -lt "${#argv[@]}" ]; do
    token=${argv[$i]}
    case $token in
      -*)
        i=$((i + 1))
        continue
        ;;
    esac
    name=$token
    break
  done
  [ -n "$name" ] || return 1
  printf 'docker:%s' "$name"
}

naming_docker_label() {
  local path=$2 args=$3 sub
  local -a argv
  read -ra argv <<< "$args"
  [ "${#argv[@]}" -gt 0 ] || return 1
  if [ "${argv[0]}" = docker-compose ]; then
    naming_compose_label "$path" "${argv[@]:1}"
    return
  fi
  sub=${argv[1]-}
  case $sub in
    compose)
      naming_compose_label "$path" "${argv[@]:2}"
      ;;
    logs)
      naming_logs_label "${argv[@]:2}"
      ;;
    "")
      return 1
      ;;
    *)
      naming_plain_label "${argv[@]:2}"
      ;;
  esac
}

naming_git_branch() {
  local path=$1 branch
  [ -n "$path" ] || return 1
  command -v git >/dev/null 2>&1 || return 1
  git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
  branch=$(git -C "$path" symbolic-ref --short -q HEAD 2>/dev/null) || return 1
  [ -n "$branch" ] || return 1
  if [ "$branch" = main ] || [ "$branch" = master ]; then
    return 1
  fi
  printf '%s' "$branch"
}

naming_proc_args() {
  local pid=$1 tpgid line=""
  [ -n "$pid" ] || return 0
  tpgid=$(ps -o tpgid= -p "$pid" 2>/dev/null)
  tpgid=${tpgid//[[:space:]]/}
  [ -n "$tpgid" ] || return 0
  [ -r "/proc/$tpgid/cmdline" ] || return 0
  line=$(tr '\0' ' ' < "/proc/$tpgid/cmdline" 2>/dev/null)
  printf '%s' "${line% }"
}

naming_meaningful_title() {
  local title=$1 cmd=$2 host=$3
  [ -n "$title" ] || return 1
  [ "$title" != "$host" ] || return 1
  [ "$title" != "$cmd" ] || return 1
  [ "${#title}" -ge 2 ] || return 1
  [[ $title =~ ^[^[:space:]]+@[^[:space:]]+: ]] && return 1
  return 0
}

LIVE_NAME_STOPWORDS=' a an the to and or of for with on in at by from is are be this that it as into via not no и в на с по для от до не что это как же ли бы '

LIVE_NAME_VERBS=' add apply fix make create update remove refactor review research implement write read run check test debug guard improve simplify rename move delete drop rewrite support handle find search investigate добавить добавь добавлю добавл исправь исправл сделай создай обнови обновл удали удалил проверь проверь найди найт посмотри напиши написал перепиши перенеси переименуй поддержи поддерживать улучши упрости реализуй реализова реализов реализовыва '

naming_agent_keyword() {
  local title=$1 token lower best="" best_score=0 score
  local -a tokens
  local file_re='\.(md|rs|ts|tsx|js|py|json|ya?ml|nix|sh|go|php|toml|lock|txt)$'
  local domain_re='^[a-z0-9-]+\.(ru|com|io|org|dev|net|me|ai|app|co)$'
  while [ -n "$title" ] && [[ ${title:0:1} != [[:alnum:]] ]]; do
    title=${title:1}
  done
  read -ra tokens <<< "$title"
  for token in "${tokens[@]}"; do
    token="${token#"${token%%[[:alnum:]]*}"}"
    token="${token%"${token##*[[:alnum:]]}"}"
    [ -n "$token" ] || continue
    [ "${#token}" -ge 2 ] || continue
    lower=${token,,}
    case " $LIVE_NAME_STOPWORDS " in *" $lower "*) continue ;; esac
    case " $LIVE_NAME_VERBS " in *" $lower "*) continue ;; esac
    score=1
    if [[ $lower =~ $domain_re ]]; then
      token=${lower%%.*}
      score=3
    elif [[ $lower =~ $file_re ]]; then
      score=3
    elif [[ $token =~ ^[A-Z0-9]{2,5}$ ]]; then
      score=2
    fi
    if [ "$score" -gt "$best_score" ]; then
      best=$token
      best_score=$score
    fi
    if [ "$score" -ge 3 ]; then
      break
    fi
  done
  if [ -z "$best" ]; then
    for token in "${tokens[@]}"; do
      token="${token#"${token%%[[:alnum:]]*}"}"
      token="${token%"${token##*[[:alnum:]]}"}"
      if [ -n "$token" ]; then
        best=$token
        break
      fi
    done
  fi
  [ -n "$best" ] || return 1
  shorten "$best"
}

label_for() {
  local cmd=$1 path=$2 title=$3 args=$4 label="" base=""
  local agent_re=${LIVE_NAME_AGENT_RE:-$LIVE_NAME_DEFAULT_AGENT_RE}
  local shell_re=${LIVE_NAME_SHELL_RE:-$LIVE_NAME_DEFAULT_SHELL_RE}
  local host=${LIVE_NAME_HOST-}
  if [[ $cmd =~ $agent_re ]] && [ -n "$title" ] && [ "$title" != "$host" ]; then
    label=$(naming_agent_keyword "$title") || label=""
    if [ -n "$label" ]; then
      printf '%s\t%s\n' "$label" "$label"
      return 0
    fi
  fi
  case $cmd in
    ssh|mosh)
      host=$(naming_ssh_dest "${args:-$cmd}")
      if [ -n "$host" ]; then
        label="$cmd:$host"
      fi
      ;;
    docker|podman|docker-compose)
      label=$(naming_docker_label "$cmd" "$path" "${args:-$cmd}") || label=""
      ;;
  esac
  if [ -z "$label" ]; then
    if [[ $cmd =~ $shell_re ]]; then
      label=$(naming_git_branch "$path") || label=""
      if [ -z "$label" ] && [ -n "$path" ]; then
        label=$(basename -- "$path")
      fi
    elif naming_meaningful_title "$title" "$cmd" "$host"; then
      label=$(shorten "$title")
    else
      label=$(naming_git_branch "$path") || label=""
      if [ -z "$label" ] && [ -n "$path" ]; then
        label=$(basename -- "$path")
      fi
    fi
  fi
  if [ -z "$label" ]; then
    label=$cmd
  fi
  label=$(shorten "$label")
  printf '%s\t%s\n' "$label" "$label"
}
