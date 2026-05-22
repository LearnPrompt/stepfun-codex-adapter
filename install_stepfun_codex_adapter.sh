#!/usr/bin/env bash
set -euo pipefail

APP_DIR="${HOME}/.cc-switch"
LOG_DIR="${APP_DIR}/logs"
BACKUP_ROOT="${APP_DIR}/backups/stepfun-codex-adapter"
ADAPTER="${APP_DIR}/stepfun_codex_adapter.py"
ADAPTER_CONFIG="${APP_DIR}/stepfun-codex-adapter-config.json"
MODEL_CATALOG="${APP_DIR}/stepfun-codex-model-catalog.json"
STATE_FILE="${APP_DIR}/stepfun-codex-adapter-state.json"
DB="${APP_DIR}/cc-switch.db"
CODEX_DIR="${HOME}/.codex"
CODEX_CONFIG="${CODEX_DIR}/config.toml"
CODEX_AUTH="${CODEX_DIR}/auth.json"
PLIST="${HOME}/Library/LaunchAgents/com.stepfun.codex-adapter.plist"
LABEL="com.stepfun.codex-adapter"
PORT="18667"
BASE_URL="http://127.0.0.1:${PORT}/v1"
PROVIDER_ID="stepfun-codex-adapter"
PROVIDER_NAME="StepFun Codex Adapter"

usage() {
  cat <<'USAGE'
StepFun Codex Adapter installer for macOS.

Usage:
  ./install_stepfun_codex_adapter.sh
  ./install_stepfun_codex_adapter.sh --uninstall
  ./install_stepfun_codex_adapter.sh --help

What it does:
  Codex / cc-switch -> local /v1/responses adapter -> StepFun /chat/completions

USAGE
}

info() {
  printf '[INFO] %s\n' "$*"
}

warn() {
  printf '[WARN] %s\n' "$*" >&2
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

require_macos() {
  [[ "$(uname -s)" == "Darwin" ]] || die "This installer currently supports macOS only."
}

need_command() {
  command -v "$1" >/dev/null 2>&1
}

launchctl_target() {
  printf 'gui/%s' "$(id -u)"
}

backup_file() {
  local src="$1"
  local dst_dir="$2"
  if [[ -e "$src" ]]; then
    mkdir -p "$dst_dir"
    cp -p "$src" "$dst_dir/"
  fi
}

json_escape() {
  python3 -c 'import json,sys; print(json.dumps(sys.argv[1], ensure_ascii=False))' "$1"
}

select_one() {
  local prompt="$1"
  local default="$2"
  shift 2
  local options=("$@")
  local input

  printf '\n%s\n' "$prompt" > /dev/tty
  local i
  for i in "${!options[@]}"; do
    printf '  %s) %s\n' "$((i + 1))" "${options[$i]}" > /dev/tty
  done
  printf '选择 [%s]: ' "$default" > /dev/tty
  IFS= read -r input < /dev/tty || true
  input="${input:-$default}"

  if [[ ! "$input" =~ ^[0-9]+$ ]] || (( input < 1 || input > ${#options[@]} )); then
    die "Invalid selection: ${input}"
  fi
  printf '%s' "${options[$((input - 1))]}"
}

read_secret() {
  local prompt="$1"
  local value
  printf '%s' "$prompt" > /dev/tty
  stty -echo < /dev/tty
  IFS= read -r value < /dev/tty || true
  stty echo < /dev/tty
  printf '\n' > /dev/tty
  printf '%s' "$value"
}

ensure_python_and_sqlite() {
  need_command python3 || die "python3 is required."
  need_command sqlite3 || die "sqlite3 is required."
}

ensure_homebrew_if_needed() {
  need_command brew || die "Homebrew is required to auto-install missing apps. Install Homebrew first, then rerun this script."
}

ensure_cc_switch() {
  if [[ -d "/Applications/CC Switch.app" || -d "${HOME}/Applications/CC Switch.app" ]]; then
    info "CC Switch app detected."
  else
    ensure_homebrew_if_needed
    info "CC Switch not found. Installing with Homebrew..."
    brew tap farion1231/ccswitch
    brew install --cask cc-switch
  fi

  mkdir -p "$APP_DIR"
  if [[ ! -f "$DB" ]]; then
    warn "CC Switch database not found. Opening CC Switch once to initialize it..."
    open -a "CC Switch" >/dev/null 2>&1 || true
    local waited=0
    while [[ ! -f "$DB" && "$waited" -lt 30 ]]; do
      sleep 1
      waited=$((waited + 1))
    done
  fi
  [[ -f "$DB" ]] || die "CC Switch database was not created. Open CC Switch once, then rerun this script."
}

ensure_codex() {
  if need_command codex; then
    info "Codex CLI detected: $(command -v codex)"
    return
  fi

  if need_command npm; then
    info "Codex CLI not found. Installing with npm..."
    npm install -g @openai/codex
    return
  fi

  ensure_homebrew_if_needed
  info "Codex CLI not found and npm is unavailable. Installing Codex with Homebrew..."
  brew install --cask codex
}

write_adapter() {
  mkdir -p "$APP_DIR" "$LOG_DIR"
  cat > "$ADAPTER" <<'PYADAPTER'
#!/usr/bin/env python3
import json
import os
import sqlite3
import socket
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOST = "127.0.0.1"
PORT = 18667
CONFIG_PATH = Path.home() / ".cc-switch" / "stepfun-codex-adapter-config.json"
DB_PATH = Path.home() / ".cc-switch" / "cc-switch.db"


def load_saved_api_key():
    if not DB_PATH.exists():
        return None
    try:
        with sqlite3.connect(DB_PATH) as conn:
            row = conn.execute(
                """
                select json_extract(settings_config, '$.auth.OPENAI_API_KEY')
                from providers
                where app_type = 'codex' and id = 'stepfun-codex-adapter'
                limit 1
                """
            ).fetchone()
        return row[0] if row and row[0] else None
    except sqlite3.Error:
        return None


def load_config():
    if not CONFIG_PATH.exists():
        return {
            "upstream": "https://api.stepfun.com/v1/chat/completions",
            "model": "step-3.5-flash-2603",
            "subscription": "normal",
        }
    with CONFIG_PATH.open("r", encoding="utf-8") as f:
        data = json.load(f)
    return {
        "upstream": data.get("upstream") or "https://api.stepfun.com/v1/chat/completions",
        "model": data.get("model") or "step-3.5-flash-2603",
        "subscription": data.get("subscription") or "normal",
        "api_key": data.get("api_key") or os.environ.get("STEPFUN_API_KEY") or load_saved_api_key(),
    }


def extract_text(value):
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        parts = [extract_text(item) for item in value]
        return "\n".join(part for part in parts if part)
    if isinstance(value, dict):
        value_type = value.get("type")
        if value_type in ("input_text", "output_text", "text"):
            return extract_text(value.get("text"))
        if value_type == "image_url":
            return "[image_url omitted by stepfun-codex-adapter]"
        if value_type in ("input_audio", "video_url"):
            return f"[{value_type} omitted by stepfun-codex-adapter]"
        for key in ("text", "content", "output", "result"):
            if key in value:
                text = extract_text(value[key])
                if text:
                    return text
        return json.dumps(value, ensure_ascii=False)
    return str(value)


def normalize_role(role):
    if role in ("developer", "system"):
        return "system"
    if role in ("assistant", "tool"):
        return role
    return "user"


def responses_to_messages(body):
    messages = []
    instructions = body.get("instructions")
    if instructions:
        messages.append({"role": "system", "content": extract_text(instructions)})

    inp = body.get("input", "")
    if isinstance(inp, str):
        if inp.strip():
            messages.append({"role": "user", "content": inp})
        return messages or [{"role": "user", "content": ""}]

    if isinstance(inp, list):
        for item in inp:
            if not isinstance(item, dict):
                text = extract_text(item)
                if text:
                    messages.append({"role": "user", "content": text})
                continue

            typ = item.get("type")
            if typ == "function_call_output":
                messages.append({
                    "role": "tool",
                    "tool_call_id": item.get("call_id") or item.get("id") or "call_unknown",
                    "content": extract_text(item.get("output")),
                })
                continue

            if typ == "function_call":
                messages.append({
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [{
                        "id": item.get("call_id") or item.get("id") or "call_unknown",
                        "type": "function",
                        "function": {
                            "name": item.get("name") or "unknown",
                            "arguments": item.get("arguments") or "{}",
                        },
                    }],
                })
                continue

            role = normalize_role(item.get("role") or ("assistant" if typ == "message" else "user"))
            text = extract_text(item.get("content"))
            if not text and typ:
                text = extract_text(item)
            if text:
                messages.append({"role": role, "content": text})

    return messages or [{"role": "user", "content": ""}]


def responses_tools_to_chat_tools(tools):
    chat_tools = []
    for tool in tools or []:
        if not isinstance(tool, dict):
            continue
        if tool.get("type") != "function":
            continue
        function = tool.get("function") or {}
        name = tool.get("name") or function.get("name")
        if not name:
            continue
        chat_tools.append({
            "type": "function",
            "function": {
                "name": name,
                "description": tool.get("description") or function.get("description") or "",
                "parameters": tool.get("parameters") or function.get("parameters") or {
                    "type": "object",
                    "properties": {},
                },
            },
        })
    return chat_tools


def sse(handler, event, data):
    payload = json.dumps(data, ensure_ascii=False, separators=(",", ":"))
    try:
        handler.wfile.write(f"event: {event}\n".encode("utf-8"))
        handler.wfile.write(f"data: {payload}\n\n".encode("utf-8"))
        handler.wfile.flush()
        return True
    except (BrokenPipeError, ConnectionResetError, socket.timeout):
        return False


def response_shell(response_id, model, status, output=None, usage=None):
    body = {
        "id": response_id,
        "object": "response",
        "created_at": int(time.time()),
        "status": status,
        "model": model,
        "output": output or [],
        "parallel_tool_calls": True,
        "tool_choice": "auto",
    }
    if usage:
        body["usage"] = usage
    return body


def output_from_chat_message(message):
    output = []
    text = message.get("content") or ""
    audio = message.get("audio") or {}
    if not text and isinstance(audio, dict):
        text = audio.get("transcript") or ""
    if text:
        output.append({
            "id": "msg_" + uuid.uuid4().hex,
            "type": "message",
            "status": "completed",
            "role": "assistant",
            "content": [{"type": "output_text", "text": text, "annotations": []}],
        })
    for call in message.get("tool_calls") or []:
        fn = call.get("function") or {}
        output.append({
            "id": "fc_" + uuid.uuid4().hex,
            "type": "function_call",
            "status": "completed",
            "call_id": call.get("id") or "call_" + uuid.uuid4().hex,
            "name": fn.get("name") or "unknown",
            "arguments": fn.get("arguments") or "{}",
        })
    return output


def mapped_usage(usage):
    if not usage:
        return None
    return {
        "input_tokens": usage.get("prompt_tokens", 0),
        "output_tokens": usage.get("completion_tokens", 0),
        "total_tokens": usage.get("total_tokens", 0),
    }


class Handler(BaseHTTPRequestHandler):
    server_version = "stepfun-codex-adapter/0.1"

    def log_message(self, fmt, *args):
        print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {self.address_string()} {fmt % args}", flush=True)

    def send_json(self, status, payload):
        self.send_response(status)
        self.send_header("content-type", "application/json; charset=utf-8")
        self.end_headers()
        self.wfile.write(json.dumps(payload, ensure_ascii=False).encode("utf-8"))

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        config = load_config()
        if path in ("/health", "/v1/health"):
            self.send_json(200, {"ok": True, "model": config["model"], "subscription": config["subscription"]})
            return
        if path in ("/models", "/v1/models"):
            self.send_json(200, {
                "object": "list",
                "data": [{
                    "id": config["model"],
                    "object": "model",
                    "created": int(time.time()),
                    "owned_by": "stepfun",
                }],
            })
            return
        self.send_error(404)

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        if not (path.startswith("/v1/responses") or path.startswith("/responses")):
            self.send_error(404)
            return
        try:
            length = int(self.headers.get("content-length", "0"))
            raw = self.rfile.read(length)
            body = json.loads(raw.decode("utf-8") or "{}")
            auth = self.headers.get("authorization") or self.headers.get("Authorization")

            config = load_config()
            if not auth and not config.get("api_key"):
                self.send_error(401, "Missing StepFun API key")
                return
            messages = responses_to_messages(body)
            max_tokens = body.get("max_output_tokens") or body.get("max_tokens") or 4096
            upstream_body = {
                "model": config["model"],
                "messages": messages,
                "stream": False,
                "max_tokens": max_tokens,
            }
            chat_tools = responses_tools_to_chat_tools(body.get("tools"))
            if chat_tools:
                upstream_body["tools"] = chat_tools
                tool_choice = body.get("tool_choice")
                if tool_choice and tool_choice != "auto":
                    upstream_body["tool_choice"] = tool_choice
            for key in ("temperature", "top_p"):
                if key in body:
                    upstream_body[key] = body[key]

            if body.get("stream", True) is not False:
                self.handle_stream(auth, config, upstream_body)
            else:
                self.handle_non_stream(auth, config, upstream_body)
        except (BrokenPipeError, ConnectionResetError, socket.timeout):
            return
        except Exception as exc:
            traceback.print_exc()
            self.send_json(500, {"error": str(exc)})

    def upstream_request(self, auth, config, upstream_body):
        upstream_auth = f"Bearer {config['api_key']}" if config.get("api_key") else auth
        req = urllib.request.Request(
            config["upstream"],
            data=json.dumps(upstream_body, ensure_ascii=False).encode("utf-8"),
            method="POST",
            headers={
                "Authorization": upstream_auth,
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
        )
        return urllib.request.urlopen(req, timeout=600)

    def fetch_upstream(self, auth, config, upstream_body):
        with self.upstream_request(auth, config, upstream_body) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def handle_non_stream(self, auth, config, upstream_body):
        try:
            data = self.fetch_upstream(auth, config, upstream_body)
        except urllib.error.HTTPError as err:
            payload = err.read().decode("utf-8", "replace")
            self.send_json(err.code, {"error": payload})
            return
        except urllib.error.URLError as err:
            self.send_json(502, {"error": str(err)})
            return

        message = (data.get("choices") or [{}])[0].get("message") or {}
        output = output_from_chat_message(message)
        result = response_shell(
            "resp_" + uuid.uuid4().hex,
            config["model"],
            "completed",
            output=output,
            usage=mapped_usage(data.get("usage")),
        )
        self.send_json(200, result)

    def handle_stream(self, auth, config, upstream_body):
        response_id = "resp_" + uuid.uuid4().hex
        self.send_response(200)
        self.send_header("content-type", "text/event-stream; charset=utf-8")
        self.send_header("cache-control", "no-cache")
        self.send_header("connection", "close")
        self.end_headers()

        if not sse(self, "response.created", {
            "type": "response.created",
            "response": response_shell(response_id, config["model"], "in_progress"),
        }):
            return

        try:
            data = self.fetch_upstream(auth, config, upstream_body)
        except urllib.error.HTTPError as err:
            detail = err.read().decode("utf-8", "replace")
            print(f"upstream HTTP {err.code}: {detail}", flush=True)
            data = {"choices": [{"message": {"content": f"StepFun upstream HTTP {err.code}: {detail[:1200]}"}}]}
        except urllib.error.URLError as err:
            detail = str(err)
            print(f"upstream URL error: {detail}", flush=True)
            data = {"choices": [{"message": {"content": f"StepFun upstream connection failed: {detail[:1200]}"}}]}

        message = (data.get("choices") or [{}])[0].get("message") or {}
        output = output_from_chat_message(message)

        for index, item in enumerate(output):
            added_item = dict(item)
            if added_item.get("type") == "message":
                added_item["status"] = "in_progress"
                added_item["content"] = []
            if not sse(self, "response.output_item.added", {
                "type": "response.output_item.added",
                "response_id": response_id,
                "output_index": index,
                "item": added_item,
            }):
                return
            if item.get("type") == "message":
                part = item["content"][0]
                if not sse(self, "response.content_part.added", {
                    "type": "response.content_part.added",
                    "response_id": response_id,
                    "item_id": item["id"],
                    "output_index": index,
                    "content_index": 0,
                    "part": {"type": "output_text", "text": "", "annotations": []},
                }):
                    return
                if not sse(self, "response.output_text.delta", {
                    "type": "response.output_text.delta",
                    "response_id": response_id,
                    "item_id": item["id"],
                    "output_index": index,
                    "content_index": 0,
                    "delta": part.get("text", ""),
                }):
                    return
                if not sse(self, "response.output_text.done", {
                    "type": "response.output_text.done",
                    "response_id": response_id,
                    "item_id": item["id"],
                    "output_index": index,
                    "content_index": 0,
                    "text": part.get("text", ""),
                }):
                    return
                if not sse(self, "response.content_part.done", {
                    "type": "response.content_part.done",
                    "response_id": response_id,
                    "item_id": item["id"],
                    "output_index": index,
                    "content_index": 0,
                    "part": part,
                }):
                    return
            if item.get("type") == "function_call":
                if not sse(self, "response.function_call_arguments.done", {
                    "type": "response.function_call_arguments.done",
                    "response_id": response_id,
                    "item_id": item["id"],
                    "output_index": index,
                    "arguments": item.get("arguments", "{}"),
                }):
                    return
            if not sse(self, "response.output_item.done", {
                "type": "response.output_item.done",
                "response_id": response_id,
                "output_index": index,
                "item": item,
            }):
                return

        sse(self, "response.completed", {
            "type": "response.completed",
            "response": response_shell(
                response_id,
                config["model"],
                "completed",
                output=output,
                usage=mapped_usage(data.get("usage")),
            ),
        })
        self.close_connection = True


def main():
    httpd = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"stepfun codex adapter listening on http://{HOST}:{PORT}", flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
PYADAPTER
  chmod 700 "$ADAPTER"
}

write_launch_agent() {
  mkdir -p "${HOME}/Library/LaunchAgents" "$LOG_DIR"
  cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>${ADAPTER}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/stepfun-codex-adapter.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/stepfun-codex-adapter.err.log</string>
</dict>
</plist>
PLIST
}

restart_launch_agent() {
  local target
  target="$(launchctl_target)"
  launchctl bootout "$target" "$PLIST" >/dev/null 2>&1 || true
  launchctl bootstrap "$target" "$PLIST"
  launchctl kickstart -k "${target}/${LABEL}"
}

wait_for_health() {
  local waited=0
  while [[ "$waited" -lt 40 ]]; do
    if /usr/bin/curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.25
    waited=$((waited + 1))
  done
  return 1
}

write_adapter_config() {
  local subscription="$1"
  local model="$2"
  local upstream="$3"
  python3 - "$ADAPTER_CONFIG" "$subscription" "$model" "$upstream" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
payload = {
    "subscription": sys.argv[2],
    "model": sys.argv[3],
    "upstream": sys.argv[4],
}
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY
  chmod 600 "$ADAPTER_CONFIG"
}

write_model_catalog() {
  local model="$1"
  MODEL_CATALOG_PATH="$MODEL_CATALOG" STEP_MODEL="$model" python3 <<'PYCATALOG'
import json
import os
from pathlib import Path

home = Path.home()
catalog_path = Path(os.environ["MODEL_CATALOG_PATH"])
model_slug = os.environ["STEP_MODEL"]
cache_path = home / ".codex" / "models_cache.json"

try:
    cache = json.loads(cache_path.read_text(encoding="utf-8"))
    models = cache.get("models") or []
    base = next((m for m in models if m.get("slug") == "gpt-5.5"), None) or models[0]
except Exception as exc:
    raise SystemExit(f"Cannot build model catalog from {cache_path}: {exc}")

model = dict(base)
model["slug"] = model_slug
model["display_name"] = "Step Router v1" if model_slug == "step-router-v1" else model_slug
model["description"] = "StepFun model exposed through the local Codex adapter."
model["priority"] = 1
model["provider"] = "stepfun_codex_adapter"
model["visibility"] = "list"
model["supported_in_api"] = True
model["context_window"] = 128000
model["max_output_tokens"] = 8192
model["supports_reasoning_summaries"] = False
model["support_verbosity"] = False
model["default_reasoning_level"] = "high"
model["supported_reasoning_levels"] = [
    {"effort": "low", "description": "Fast responses with lighter reasoning"},
    {"effort": "medium", "description": "Balances speed and reasoning depth"},
    {"effort": "high", "description": "Greater reasoning depth for coding tasks"},
]
if "base_instructions" in model:
    model["base_instructions"] = model["base_instructions"].replace(
        "You are Codex, a coding agent based on GPT-5.",
        f"You are Codex, a coding agent running through StepFun {model_slug}.",
    )

catalog_path.parent.mkdir(parents=True, exist_ok=True)
catalog_path.write_text(json.dumps({"models": [model]}, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
catalog_path.chmod(0o644)
PYCATALOG
}

configure_cc_switch_and_codex() {
  local subscription="$1"
  local model="$2"
  local api_key="$3"
  local backup_dir="$4"
  local upstream="$5"

  STEP_SUBSCRIPTION="$subscription" \
  STEP_MODEL="$model" \
  STEP_API_KEY="$api_key" \
  STEP_BACKUP_DIR="$backup_dir" \
  STEP_UPSTREAM="$upstream" \
  STEP_BASE_URL="$BASE_URL" \
  STEP_PROVIDER_ID="$PROVIDER_ID" \
  STEP_PROVIDER_NAME="$PROVIDER_NAME" \
  STEP_MODEL_CATALOG="$MODEL_CATALOG" \
  python3 <<'PYCONFIG'
import json
import os
import shutil
import sqlite3
import time
from pathlib import Path

home = Path.home()
app_dir = home / ".cc-switch"
db = app_dir / "cc-switch.db"
settings_path = app_dir / "settings.json"
state_path = app_dir / "stepfun-codex-adapter-state.json"
codex_dir = home / ".codex"
config_path = codex_dir / "config.toml"
auth_path = codex_dir / "auth.json"
model_catalog = Path(os.environ["STEP_MODEL_CATALOG"])

provider_id = os.environ["STEP_PROVIDER_ID"]
provider_name = os.environ["STEP_PROVIDER_NAME"]
subscription = os.environ["STEP_SUBSCRIPTION"]
model = os.environ["STEP_MODEL"]
api_key = os.environ["STEP_API_KEY"]
backup_dir = Path(os.environ["STEP_BACKUP_DIR"])
upstream = os.environ["STEP_UPSTREAM"]
base_url = os.environ["STEP_BASE_URL"]
app_type = "codex"
now = int(time.time() * 1000)

config = f'''model_catalog_json = "{model_catalog}"
model = "{model}"
model_provider = "stepfun_codex_adapter"
model_reasoning_effort = "high"
disable_response_storage = true

[model_providers.stepfun_codex_adapter]
name = "StepFun Codex Adapter"
base_url = "{base_url}"
wire_api = "responses"
requires_openai_auth = false
request_max_retries = 2
stream_max_retries = 2
stream_idle_timeout_ms = 300000
'''


def read_json(path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def write_json(path, data, mode=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    if mode is not None:
        path.chmod(mode)


def provider_exists(con, provider):
    row = con.execute(
        "select 1 from providers where app_type=? and id=?",
        (app_type, provider),
    ).fetchone()
    return row is not None


def get_current_provider(con):
    local_settings = read_json(settings_path, {})
    local_id = local_settings.get("currentProviderCodex") or local_settings.get("current_provider_codex")
    if local_id and provider_exists(con, local_id):
        row = con.execute(
            "select id,name from providers where app_type=? and id=?",
            (app_type, local_id),
        ).fetchone()
        return row
    row = con.execute(
        "select id,name from providers where app_type=? and is_current=1 limit 1",
        (app_type,),
    ).fetchone()
    return row


def apply_current_provider(con, provider):
    con.execute("update providers set is_current=0 where app_type=?", (app_type,))
    con.execute("update providers set is_current=1 where app_type=? and id=?", (app_type, provider))
    local_settings = read_json(settings_path, {})
    if not isinstance(local_settings, dict):
        local_settings = {}
    local_settings["currentProviderCodex"] = provider
    local_settings.pop("current_provider_codex", None)
    write_json(settings_path, local_settings)


con = sqlite3.connect(db)
previous = get_current_provider(con)
previous_id = previous[0] if previous else None
previous_name = previous[1] if previous else None

if previous_id and previous_id != provider_id:
    row = con.execute(
        "select settings_config from providers where app_type=? and id=?",
        (app_type, previous_id),
    ).fetchone()
    if row:
        (backup_dir / "previous_provider_settings_config.json").write_text(row[0] or "{}", encoding="utf-8")

state = read_json(state_path, {})
if not state.get("previous_provider_id") or previous_id != provider_id:
    state.update({
        "previous_provider_id": previous_id,
        "previous_provider_name": previous_name,
        "backup_dir": str(backup_dir),
        "installed_at_ms": now,
    })
state.update({
    "subscription": subscription,
    "model": model,
    "upstream": upstream,
    "provider_id": provider_id,
})
write_json(state_path, state, 0o600)

settings = {"auth": {"auth_mode": "apikey", "OPENAI_API_KEY": api_key}, "config": config}
meta = {
    "commonConfigEnabled": True,
    "endpointAutoSelect": False,
    "subscription": subscription,
    "upstream": upstream,
}
max_sort = con.execute(
    "select coalesce(max(sort_index), -1) from providers where app_type=?",
    (app_type,),
).fetchone()[0]
con.execute(
    """
    insert into providers (
        id, app_type, name, settings_config, website_url, category, created_at, sort_index,
        notes, icon, icon_color, meta, is_current, in_failover_queue, cost_multiplier,
        limit_daily_usd, limit_monthly_usd, provider_type
    ) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, '1.0', NULL, NULL, NULL)
    on conflict(id, app_type) do update set
        name=excluded.name,
        settings_config=excluded.settings_config,
        website_url=excluded.website_url,
        category=excluded.category,
        notes=excluded.notes,
        icon=excluded.icon,
        icon_color=excluded.icon_color,
        meta=excluded.meta,
        cost_multiplier=excluded.cost_multiplier
    """,
    (
        provider_id,
        app_type,
        provider_name,
        json.dumps(settings, ensure_ascii=False, separators=(",", ":")),
        "https://platform.stepfun.com/docs/zh/step-plan/integrations/reasoning-api",
        "third_party",
        now,
        max_sort + 1,
        "Local adapter for StepFun. Codex Responses API on localhost -> StepFun Chat Completions upstream.",
        "custom-icon",
        "#2563EB",
        json.dumps(meta, ensure_ascii=False, separators=(",", ":")),
    ),
)
con.execute(
    "delete from provider_endpoints where provider_id=? and app_type=?",
    (provider_id, app_type),
)
con.execute(
    "insert into provider_endpoints(provider_id, app_type, url, added_at) values (?, ?, ?, ?)",
    (provider_id, app_type, base_url, now),
)
apply_current_provider(con, provider_id)
con.commit()
con.close()

common_row = sqlite3.connect(db).execute(
    "select value from settings where key='common_config_codex'",
).fetchone()
common_config = (common_row[0] if common_row and common_row[0] else "").strip()
final_config = config.strip()
if common_config:
    final_config = final_config + "\n\n" + common_config

codex_dir.mkdir(parents=True, exist_ok=True)
config_path.write_text(final_config + "\n", encoding="utf-8")
PYCONFIG
}

install_adapter() {
  require_macos
  ensure_python_and_sqlite
  ensure_cc_switch
  ensure_codex

  local subscription_label subscription upstream model api_key backup_dir ts
  subscription_label="$(select_one "请选择 StepFun 订阅类型：" "2" "普通订阅" "Step-Plan 订阅")"
  if [[ "$subscription_label" == "普通订阅" ]]; then
    subscription="normal"
    upstream="https://api.stepfun.com/v1/chat/completions"
    model="$(select_one "请选择普通订阅模型：" "1" "step-3.5-flash-2603" "step-3.5-flash")"
  else
    subscription="step-plan"
    upstream="https://api.stepfun.com/step_plan/v1/chat/completions"
    model="$(select_one "请选择 Step-Plan 模型：" "1" "step-router-v1" "step-3.5-flash-2603" "step-3.5-flash")"
  fi

  api_key="${STEP_API_KEY:-${STEPFUN_API_KEY:-}}"
  if [[ -z "$api_key" ]]; then
    api_key="$(read_secret "请输入 StepFun API Key: ")"
  fi
  [[ -n "$api_key" ]] || die "API Key cannot be empty."

  ts="$(date +%Y%m%d-%H%M%S)"
  backup_dir="${BACKUP_ROOT}/${ts}"
  mkdir -p "$backup_dir"
  backup_file "$CODEX_CONFIG" "$backup_dir"
  backup_file "$CODEX_AUTH" "$backup_dir"
  backup_file "$DB" "$backup_dir"

  write_adapter_config "$subscription" "$model" "$upstream"
  write_model_catalog "$model"
  write_adapter
  write_launch_agent

  osascript -e 'tell application "CC Switch" to quit' >/dev/null 2>&1 || true
  configure_cc_switch_and_codex "$subscription" "$model" "$api_key" "$backup_dir" "$upstream"
  restart_launch_agent

  if ! wait_for_health; then
    die "Adapter failed to start. Check ${LOG_DIR}/stepfun-codex-adapter.err.log"
  fi

  open -a "CC Switch" >/dev/null 2>&1 || true
  printf '\nInstalled successfully.\n'
  printf 'Codex provider: %s\n' "$PROVIDER_NAME"
  printf 'Subscription: %s\n' "$subscription"
  printf 'Model: %s\n' "$model"
  printf 'Adapter health: http://127.0.0.1:%s/health\n' "$PORT"
  printf 'Next: restart Codex App.\n'
}

stop_launch_agent() {
  local target
  target="$(launchctl_target)"
  launchctl bootout "$target" "$PLIST" >/dev/null 2>&1 || true
}

restore_or_rewrite_codex() {
  python3 <<'PYRESTORE'
import json
import shutil
import sqlite3
from pathlib import Path

home = Path.home()
app_dir = home / ".cc-switch"
db = app_dir / "cc-switch.db"
state_path = app_dir / "stepfun-codex-adapter-state.json"
settings_path = app_dir / "settings.json"
codex_dir = home / ".codex"
config_path = codex_dir / "config.toml"
auth_path = codex_dir / "auth.json"
provider_id = "stepfun-codex-adapter"
app_type = "codex"


def read_json(path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def write_json(path, data, mode=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    if mode is not None:
        path.chmod(mode)


def provider_exists(con, pid):
    row = con.execute("select 1 from providers where app_type=? and id=?", (app_type, pid)).fetchone()
    return row is not None


def current_provider(con):
    row = con.execute("select id from providers where app_type=? and is_current=1 limit 1", (app_type,)).fetchone()
    return row[0] if row else None


def set_current(con, pid):
    con.execute("update providers set is_current=0 where app_type=?", (app_type,))
    con.execute("update providers set is_current=1 where app_type=? and id=?", (app_type, pid))
    settings = read_json(settings_path, {})
    if not isinstance(settings, dict):
        settings = {}
    settings["currentProviderCodex"] = pid
    settings.pop("current_provider_codex", None)
    write_json(settings_path, settings)


state = read_json(state_path, {})
backup_dir = Path(state.get("backup_dir") or "")

if db.exists():
    con = sqlite3.connect(db)
    cur = current_provider(con)
    previous = state.get("previous_provider_id")
    backup_dir = Path(state.get("backup_dir") or "")
    fallback = None
    if previous and provider_exists(con, previous):
        fallback = previous
    elif provider_exists(con, "codex-official"):
        fallback = "codex-official"
    else:
        row = con.execute(
            "select id from providers where app_type=? and name like '%OpenAI%' order by is_current desc, sort_index asc limit 1",
            (app_type,),
        ).fetchone()
        fallback = row[0] if row else None

    con.execute("delete from provider_endpoints where app_type=? and provider_id=?", (app_type, provider_id))
    con.execute("delete from providers where app_type=? and id=?", (app_type, provider_id))
    previous_settings = backup_dir / "previous_provider_settings_config.json"
    if fallback and previous_settings.exists():
        con.execute(
            "update providers set settings_config=? where app_type=? and id=?",
            (previous_settings.read_text(encoding="utf-8"), app_type, fallback),
        )
    if cur == provider_id and fallback:
        set_current(con, fallback)
    con.commit()
    con.close()

restored = False
if backup_dir.exists():
    backup_config = backup_dir / "config.toml"
    backup_auth = backup_dir / "auth.json"
    if backup_config.exists():
        codex_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(backup_config, config_path)
        restored = True
    if backup_auth.exists():
        codex_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(backup_auth, auth_path)

if not restored and not config_path.exists():
    codex_dir.mkdir(parents=True, exist_ok=True)
    config_path.write_text('model = "gpt-5.5"\nmodel_reasoning_effort = "medium"\n', encoding="utf-8")
PYRESTORE
}

uninstall_adapter() {
  require_macos
  ensure_python_and_sqlite
  stop_launch_agent
  restore_or_rewrite_codex
  rm -f "$PLIST" "$ADAPTER" "$ADAPTER_CONFIG" "$MODEL_CATALOG" "$STATE_FILE"
  open -a "CC Switch" >/dev/null 2>&1 || true
  printf 'Uninstalled StepFun Codex Adapter.\n'
  printf 'Next: restart Codex App.\n'
}

main() {
  case "${1:-}" in
    -h|--help)
      usage
      ;;
    --uninstall)
      uninstall_adapter
      ;;
    "")
      install_adapter
      ;;
    *)
      usage >&2
      die "Unknown argument: $1"
      ;;
  esac
}

main "$@"
