#!/usr/bin/env python3
"""Release source policy: noFriction has Apple on-device and one user-entered AI endpoint.

Provider presets (OpenRouter, OpenAI, Anthropic, Meta Muse, xAI, Mistral) are UI
convenience over that endpoint: static data that pre-fills the base URL and model.
OpenRouter's entry also carries its one-click sign-in (OAuth PKCE) that issues the
user's own key (owner decision 2026-10-22). This guard allows exactly that curated
table (the same ids, hosts, sign-in URLs and default models on the Mac and iOS),
and still fails on:

- a credential literal anywhere in source (key shapes, `apiKey = "..."`, Bearer literals)
- a provider marked default/active at first run, or a preset selected without a click
- a provider or AI-service host anywhere other than the two preset tables
- network calls at startup or on save (only explicit clicks may reach the network: Connect,
  Paste key and connect, Sign in, Find AI on this Mac, Test connection, model refresh)
- a listening socket anywhere but Sync and the sign-in's loopback callback (127.0.0.1/::1)
- retired cloud transcription modules, compile-time credential injection,
  bundled environment files, network/speech APIs in the watch app, and network
  APIs in the iPhone screen-capture broadcast extension
- Sync with your iPhone (docs/SYNC.md) reaching anything but the paired device
  on the local network: the sync code may hold no URL, HTTP client or AI call;
  the Mac listener starts only through `sync::start` (gated on Pro and on sync
  being turned on), refuses non-local addresses and advertises only
  `_nofriction._tcp`; the iPhone only connects (NWConnection, pinned TLS) and
  never syncs from app startup code

Model-download URLs are intentionally allowed; they install local transcription
models and are not AI inference endpoints. Runtime tests remain the behavioral
verification. The signed artifact is scanned separately by
scan-release-credentials.py.
"""
import argparse, json, re, sys
from pathlib import Path

# The only provider presets allowed, and the only places their hosts may appear.
CURATED = {
    'openrouter': {'base_url': 'https://openrouter.ai/api/v1', 'key_host': 'openrouter.ai',
                   'sign_in': 'https://openrouter.ai/auth', 'exchange': 'https://openrouter.ai/api/v1/auth/keys'},
    'openai':    {'base_url': 'https://api.openai.com/v1',    'key_host': 'platform.openai.com', 'sign_in': '', 'exchange': ''},
    'anthropic': {'base_url': 'https://api.anthropic.com/v1', 'key_host': 'platform.claude.com', 'sign_in': '', 'exchange': ''},
    'meta':      {'base_url': 'https://api.meta.ai/v1',       'key_host': 'dev.meta.ai', 'sign_in': '', 'exchange': ''},
    'xai':       {'base_url': 'https://api.x.ai/v1',          'key_host': 'console.x.ai', 'sign_in': '', 'exchange': ''},
    'mistral':   {'base_url': 'https://api.mistral.ai/v1',    'key_host': 'console.mistral.ai', 'sign_in': '', 'exchange': ''},
}
MAC_TABLE = ('src-tauri/src/ai/providers.rs', r'pub static ENDPOINT_PRESETS: &\[EndpointPreset\] = &\[', '\n];')
IOS_TABLE = ('ios/NoFriction/AI/AIProvider.swift', r'static let all: \[AIPreset\] = \[', '\n    ]')

# Any AI-service host: retired ones (never allowed) plus the preset hosts (table only).
AI_HOSTS = re.compile(
    r'(?:api\.(?:openai\.com|anthropic\.com|deepgram\.com|gladia\.io|groq\.com|x\.ai|mistral\.ai|meta\.ai|deepseek\.com|perplexity\.ai|together\.xyz|together\.ai)'
    r'|generativelanguage\.googleapis\.com|speech\.googleapis\.com|openrouter\.ai'
    r'|platform\.openai\.com|platform\.claude\.com|console\.anthropic\.com|console\.x\.ai|console\.mistral\.ai|dev\.meta\.ai)', re.I)
RETIRED_HOSTS = re.compile(
    r'(?:api\.(?:deepgram\.com|gladia\.io|groq\.com|deepseek\.com|perplexity\.ai|together\.xyz|together\.ai)'
    r'|generativelanguage\.googleapis\.com|speech\.googleapis\.com)', re.I)

# Credential literals. Thresholds sit above the short synthetic shapes used in
# unit tests and below every real key format.
KEY_SHAPES = re.compile(
    r'\b(?:sk-(?:proj-|svcacct-|ant-)?[A-Za-z0-9_-]{32,}|AIza[A-Za-z0-9_-]{35}\b|gsk_[A-Za-z0-9]{24,}|xai-[A-Za-z0-9_-]{24,}'
    r'|pplx-[A-Za-z0-9_-]{24,}|hf_[A-Za-z0-9]{24,}|(?:AKIA|ASIA)[A-Z0-9]{16}\b)')
NAMED_LITERAL = re.compile(r'''(?i)\b(?:api_?key|apikey|secret|access_?token|auth_?token|bearer_?token|password|credential)\w*["']?\s*[:=]\s*(?:Some\()?\s*["']([^"'\r\n]{24,})["']''')
AUTH_LITERAL = re.compile(r'''(?i)(?:Authorization|x-api-key)["']?\s*[,=:]\s*["']((?:Bearer |Token |Basic )?[A-Za-z0-9_+./=-]{24,})["']''')
PLACEHOLDER = re.compile(r'(?i)fixture|synthetic|stub|placeholder|example|test|dummy|canary|changeme|your[_-]|redacted|<|\.\.\.|\{\}')

# Network APIs the broadcast extension may never touch (URL loading, sockets,
# Network.framework, streams, web views, multipeer, CloudKit, uploads).
BROADCAST_NETWORK = re.compile(
    r'\b(?:URLSession\w*|URLRequest|NSURLConnection|NWConnection|NWListener|NWPathMonitor|NWEndpoint|NWBrowser'
    r'|CFSocket\w*|CFStreamCreate\w*|InputStream|OutputStream|Stream\.getStreamsToHost|WKWebView|MCSession|CKContainer'
    r'|sendBroadcast|uploadTask|dataTask|socket\(|connect\(|getaddrinfo|SCNetworkReachability\w*)\b'
    r'|^\s*import\s+(?:Network|WebKit|MultipeerConnectivity|CloudKit|CFNetwork)\b', re.M)

def table_block(root, spec):
    path, start, end = spec
    text = (root / path).read_text()
    m = re.search(start, text)
    if not m:
        return text, None
    stop = text.find(end, m.end())
    if stop < 0:
        return text, None
    block = text[m.end():stop]
    return text[:m.start()] + text[stop:], block

def body_after(text, signature):
    """Brace-balanced body of the first function whose signature matches."""
    m = re.search(signature, text)
    if not m:
        return None
    i = text.find('{', m.end())
    if i < 0:
        return None
    depth = 0
    for j in range(i, len(text)):
        if text[j] == '{':
            depth += 1
        elif text[j] == '}':
            depth -= 1
            if depth == 0:
                return text[i:j + 1]
    return None

def rust_strings(code):
    """The string literals of Rust source (comments, char literals and lifetimes skipped)."""
    out, i, n = [], 0, len(code)
    while i < n:
        if code.startswith('//', i):
            j = code.find('\n', i)
            i = n if j < 0 else j
        elif code.startswith('/*', i):
            j = code.find('*/', i + 2)
            i = n if j < 0 else j + 2
        elif code[i] == 'r' and (i == 0 or not (code[i - 1].isalnum() or code[i - 1] == '_')) and re.match(r'r#*"', code[i:]):
            m = re.match(r'r(#*)"', code[i:])
            end = '"' + m.group(1)
            j = code.find(end, i + m.end())
            j = n if j < 0 else j
            out.append(code[i + m.end():j])
            i = j + len(end)
        elif code[i] == '"':
            j = i + 1
            while j < n and code[j] != '"':
                j += 2 if code[j] == '\\' else 1
            out.append(code[i + 1:j])
            i = j + 1
        elif code[i] == "'":
            m = re.match(r"'(?:\\.|[^\\'])'", code[i:])
            i += m.end() if m else 1
        else:
            i += 1
    return out

def audit(root):
    errors = []
    def need(condition, message):
        if not condition:
            errors.append(message)

    # --- Mac provider table (Apple + custom only) and preset table ---------
    rust = (root / 'src-tauri/src/ai/providers.rs').read_text()
    block = rust.split('pub static PRESETS: &[Preset] = &[', 1)[1].split('\n];', 1)[0]
    ids = re.findall(r'\bid:\s*([^,]+),', block)
    need(ids == ['APPLE_PROVIDER', '"custom"'], 'Mac AI provider table must contain only Apple and custom')
    custom = block.split('id: "custom",', 1)[-1]
    need(re.search(r'base_url:\s*""\s*,', custom), 'Mac custom endpoint must start empty')
    need(not re.search(r'https?://|\bkey_prefixes:\s*&\[\s*"|\bkey_url:\s*"[^\"]', block), 'Provider table must not contain network URLs or credential routing')
    need(re.search(r'#\[derive\([^\]]*\bDefault\b[^\]]*\)\]\s*pub struct AiConfig\b', rust.replace(rust, (root / 'src-tauri/src/ai/config.rs').read_text())),
         'Mac AiConfig must derive Default (no provider active at first run)')
    config_rs = (root / 'src-tauri/src/ai/config.rs').read_text()
    need('impl Default for AiConfig' not in config_rs, 'Mac AiConfig must not hand-write a Default with a provider')

    _, mac_block = table_block(root, MAC_TABLE)
    need(mac_block is not None, 'Mac preset table missing')
    mac = {}
    if mac_block:
        for entry in re.findall(r'EndpointPreset\s*\{(.*?)\},', mac_block, re.S):
            f = dict(re.findall(r'\b(\w+):\s*"([^"]*)"', entry))
            mac[f.get('id')] = f
        need(list(mac) == list(CURATED), f'Mac preset ids must be exactly {list(CURATED)}, got {list(mac)}')
        for pid, want in CURATED.items():
            f = mac.get(pid, {})
            need(f.get('base_url') == want['base_url'], f'Mac preset {pid} base_url must be {want["base_url"]}')
            need(f.get('key_url', '').startswith('https://' + want['key_host']), f'Mac preset {pid} key_url must be on {want["key_host"]}')
            need(bool(f.get('default_model')), f'Mac preset {pid} needs a default_model')
            need(f.get('sign_in_url', None) == want['sign_in'], f'Mac preset {pid} sign_in_url must be {want["sign_in"]!r}')
            need(f.get('key_exchange_url', None) == want['exchange'], f'Mac preset {pid} key_exchange_url must be {want["exchange"]!r}')
        need(not re.search(r'\b(?:default|selected|active|preselected|is_default)\s*:', mac_block), 'Mac preset table must not mark any preset default/active/selected')
        need(not re.search(r'\b(?:key|api_key|token|secret)\s*:\s*"[^"]+"', mac_block), 'Mac preset table must not carry a key')

    # --- iOS provider table and preset table --------------------------------
    swift_full = (root / 'ios/NoFriction/AI/AIProvider.swift').read_text()
    table = re.search(r'static let all:\s*\[AIProvider\]\s*=\s*\[([^\]]+)\]', swift_full)
    need(table and set(re.findall(r'\.(\w+)', table.group(1))) == {'custom', 'apple'}, 'iOS AI provider table must contain only Apple and custom')
    need(set(re.findall(r'AIProvider\(id:\s*"([^\"]+)"', swift_full)) == {'custom', 'apple'}, 'iOS must define no named provider ids')
    _, ios_block = table_block(root, IOS_TABLE)
    need(ios_block is not None, 'iOS preset table missing')
    ios = {}
    if ios_block:
        for entry in re.findall(r'AIPreset\((.*?)\),\s*(?:\n|$)', ios_block, re.S):
            f = dict(re.findall(r'\b(\w+):\s*"([^"]*)"', entry))
            ios[f.get('id')] = f
        need(list(ios) == list(CURATED), f'iOS preset ids must be exactly {list(CURATED)}, got {list(ios)}')
        for pid, want in CURATED.items():
            f = ios.get(pid, {})
            need(f.get('baseURL') == want['base_url'], f'iOS preset {pid} baseURL must be {want["base_url"]}')
            need(f.get('keyURL', '').startswith('https://' + want['key_host']), f'iOS preset {pid} keyURL must be on {want["key_host"]}')
            need(f.get('defaultModel') and f.get('defaultModel') == mac.get(pid, {}).get('default_model'),
                 f'iOS preset {pid} default model must match the Mac table')
            need(f.get('signInURL', '') == want['sign_in'], f'iOS preset {pid} signInURL must be {want["sign_in"]!r}')
            need(f.get('keyExchangeURL', '') == want['exchange'], f'iOS preset {pid} keyExchangeURL must be {want["exchange"]!r}')
        need(not re.search(r'\b(?:isDefault|selected|active|preselected)\s*:', ios_block), 'iOS preset table must not mark any preset default/active/selected')
        need(not re.search(r'\b(?:key|apiKey|token|secret)\s*:\s*"[^"]+"', ios_block), 'iOS preset table must not carry a key')

    # --- Nothing selected without a click ----------------------------------
    ai_settings = (root / 'ios/NoFriction/AI/AISettings.swift').read_text()
    need(not re.search(r'activeProviderID\s*=\s*"', ai_settings), 'iOS must not assign a literal active provider')
    settings_view = (root / 'ios/NoFriction/Views/SettingsView.swift').read_text()
    need(re.search(r'var selectedCard:\s*String\?\s*\n', settings_view), 'iOS preset card selection must start nil')
    tsx = (root / 'src/features/settings/AIProviderSettings.tsx').read_text()
    need(re.search(r'useState<string \| null>\(null\)', tsx), 'Mac preset card selection must start null')
    need(not re.search(r'useState\(\s*"(?:openai|anthropic|meta|xai|mistral)"', tsx), 'Mac settings must not pre-select a preset')
    presets_ts = (root / 'src/lib/aiPresets.ts').read_text()
    need(not re.search(r'https?://', presets_ts), 'Mac preset helpers must carry no URL (the table comes from the backend)')

    # --- No network at startup or on save ----------------------------------
    init_body = body_after(config_rs, r'pub async fn init\(')
    need(init_body is not None and not re.search(r'\bclient::|reqwest|list_models|probe\(', init_body), 'Mac AI config init must not touch the network')
    lib_rs = (root / 'src-tauri/src/lib.rs').read_text()
    need(not re.search(r'ai::(?:client::(?:probe|list_models|run|complete)|commands::ai_(?:test|list_models)|connect::\w+)\s*\(', lib_rs), 'Mac startup must not call AI network functions')
    connect_rs = (root / 'src-tauri/src/ai/connect.rs').read_text()
    connect_code = re.split(r'#\[cfg\(test\)\]\s*mod \w+\s*\{', connect_rs, maxsplit=1)[0]
    binds = re.findall(r'TcpListener::bind\(([^)]*)\)', connect_code)
    need(binds and all(re.search(r'"127\.0\.0\.1:0"|"\[::1\]:\{\}"', b) for b in binds),
         'The sign-in callback may listen only on loopback (127.0.0.1 / ::1)')
    need(not re.search(r'https?://(?!127\.0\.0\.1|localhost)', connect_code), 'ai/connect.rs must hold no service URL (sign-in URLs come from the preset table)')
    for fn in ('ai_connect', 'ai_sign_in', 'ai_find_local'):
        need(re.search(rf'#\[tauri::command[^\]]*\]\s*pub async fn {fn}\(', connect_rs), f'{fn} must be a command (runs only on a click)')
    set_endpoint = body_after((root / 'src-tauri/src/ai/commands.rs').read_text(), r'pub async fn ai_set_custom_endpoint\(')
    save_key = body_after((root / 'src-tauri/src/ai/commands.rs').read_text(), r'pub async fn ai_save_key\(')
    for name, body in (('ai_set_custom_endpoint', set_endpoint), ('ai_save_key', save_key)):
        need(body is not None and not re.search(r'\bclient::|probe\(|list_models\(', body), f'Mac {name} must not probe the network on save')
    for effect in re.findall(r'useEffect\(\(\) => \{(.*?)\n    \}, \[', tsx, re.S):
        need(not re.search(r'ai\.(?:test|listModels)\(', effect), 'Mac settings must not test or list models automatically (only on click)')
    need(not re.search(r'\b(?:URLSession|AIClient)\b', ai_settings), 'iOS AISettings must not reach the network')
    need(not re.search(r'\b(?:URLSession|AIClient)\b', swift_full), 'iOS AIProvider/presets must not reach the network')
    app_swift = (root / 'ios/NoFriction/App/NoFrictionApp.swift').read_text()
    need(not re.search(r'testConnection|URLSession', app_swift), 'iOS app startup must not probe the network')
    save_body = body_after(settings_view, r'func saveEndpoint\(')
    need(save_body is not None and not re.search(r'testConnection|URLSession|AIClient', save_body), 'iOS save must not probe the network')
    for fn in ('func choose(', 'func chooseCustom(', 'func loadSaved('):
        body = body_after(settings_view, re.escape(fn))
        need(body is not None and not re.search(r'testConnection|URLSession|AIClient|saveEndpoint|settings\.save\(', body), f'iOS {fn} must only fill the form')

    # --- Sync is device to device on the local network (docs/SYNC.md) -------
    sync_dir = root / 'src-tauri/src/sync'
    need(sync_dir.is_dir(), 'Mac sync module missing (src-tauri/src/sync)')
    for path in sorted(sync_dir.rglob('*.rs')):
        rel = path.relative_to(root)
        text = path.read_text()
        # Everything but inline test modules (`#[cfg(test)] mod x { … }`) and tests.rs
        code = re.split(r'#\[cfg\(test\)\]\s*mod \w+\s*\{', text, maxsplit=1)[0] if path.name != 'tests.rs' else ''
        need(not re.search(r'https?://', code), f'Sync code must not hold a URL: {rel}')
        need(not re.search(r'\b(?:reqwest|ureq|hyper|tokio_tungstenite)\b', code), f'Sync code must not use an HTTP client: {rel}')
        need(not re.search(r'\b(?:crate::ai|ai_client|ai::client|vlm_client)\b', code), f'Sync code must not call AI: {rel}')
    sync_mod = (sync_dir / 'mod.rs').read_text()
    start_body = body_after(sync_mod, r'pub async fn start\(')
    need(start_body is not None and start_body.find('require_pro_feature(ProFeature::Sync)') != -1
         and start_body.find('require_pro_feature(ProFeature::Sync)') < start_body.find('TcpListener::bind'),
         'Mac sync::start must check Pro before it binds the listener')
    enabled_body = body_after(sync_mod, r'pub fn start_if_enabled\(')
    need(enabled_body is not None and '"enabled"' in enabled_body, 'Mac sync::start_if_enabled must check that sync is turned on')
    for path in (root / 'src-tauri/src').rglob('*.rs'):
        if sync_dir in path.parents:
            continue
        text = re.split(r'#\[cfg\(test\)\]\s*mod \w+\s*\{', path.read_text(), maxsplit=1)[0]
        if path == root / 'src-tauri/src/ai/connect.rs':
            text = re.sub(r'TcpListener::bind\((?:"127\.0\.0\.1:0"|format!\("\[::1\]:\{\}", port\))\)', '', text)
        need(not re.search(r'\bsync::start\(|TcpListener::bind|DNSServiceRegister', text),
             f'Only the sync module (and the sign-in loopback) may listen or advertise: {path.relative_to(root)}')
    need('sync::start_if_enabled(' in lib_rs, 'Mac startup may start sync only through sync::start_if_enabled')
    server_rs = (sync_dir / 'server.rs').read_text()
    need(re.search(r'if !is_local_addr\(&addr\.ip\(\)\)', server_rs), 'Mac sync listener must refuse non-local addresses')
    need(re.search(r'SERVICE_TYPE: &str = "_nofriction\._tcp"', (sync_dir / 'bonjour.rs').read_text()), 'Mac must advertise only _nofriction._tcp')
    ios_sync = sorted((root / 'ios/NoFriction/Sync').glob('*.swift'))
    need(ios_sync, 'iOS sync sources missing (ios/NoFriction/Sync)')
    for path in ios_sync:
        text = path.read_text()
        rel = path.relative_to(root)
        need(not re.search(r'https?://', text), f'iOS sync code must not hold a URL: {rel}')
        need(not re.search(r'\b(?:URLSession|URLRequest|AIClient|NWListener)\b', text), f'iOS sync code must only connect to the paired Mac: {rel}')
    need(not re.search(r'syncNow\(|SyncSession\.run', app_swift), 'iOS app startup must not sync (only foreground, recording stop and Sync now)')
    # The sign-in's loopback callback is the only listener on the iPhone
    sign_in = root / 'ios/NoFriction/AI/ProviderSignIn.swift'
    for path in (root / 'ios').rglob('*.swift'):
        if 'Tests' in str(path.relative_to(root)) or path == sign_in:
            continue
        need('NWListener' not in path.read_text(), f'Only the sign-in callback may listen on the iPhone: {path.relative_to(root)}')
    sign_in_text = sign_in.read_text() if sign_in.exists() else ''
    need(re.search(r'requiredLocalEndpoint\s*=\s*NWEndpoint\.hostPort\(host:\s*\.ipv4\(\.loopback\)', sign_in_text),
         'The iPhone sign-in listener must bind to 127.0.0.1')
    need(not re.search(r'https?://(?!localhost)', sign_in_text.split('// MARK: Exchange')[0]),
         'ProviderSignIn must hold no service URL (sign-in URLs come from the preset table)')
    need('_nofriction._tcp' in (root / 'ios/project.yml').read_text(), 'iOS must declare NSBonjourServices _nofriction._tcp')

    # --- Transcription stays local -----------------------------------------
    trans = (root / 'src-tauri/src/transcription/mod.rs').read_text()
    enum = re.search(r'pub enum ProviderType\s*\{([^}]+)\}', trans).group(1)
    enum = re.sub(r'//[^\n]*', '', enum)
    need(re.findall(r'\b[A-Z]\w*\b', enum) == ['Local'], 'Mac transcription must expose only local execution')
    need(not re.search(r'pub mod (deepgram|gemini|gladia|google_stt)\s*;', trans), 'Retired cloud transcription modules must not compile')

    # --- Hosts only in the tables; no credential literals; no env! keys ----
    paths = []
    for folder in ('src', 'src-tauri/src', 'ios/NoFriction', 'ios/Shared', 'ios/NoFrictionWatch', 'ios/NoFrictionTests',
                   'ios/NoFrictionBroadcast', 'ios/ScreenCaptureShared', 'ios/NoFrictionWidgets'):
        paths.extend(p for p in (root / folder).rglob('*') if p.is_file() and p.suffix in {'.rs', '.ts', '.tsx', '.swift'})
    paths.extend(root / 'src-tauri' / name for name in ('tauri.conf.json', 'tauri.mas.conf.json', 'build.rs'))
    tables = {str(root / MAC_TABLE[0]): MAC_TABLE, str(root / IOS_TABLE[0]): IOS_TABLE}
    for path in paths:
        rel = path.relative_to(root)
        text = path.read_text()
        outside = table_block(root, tables[str(path)])[0] if str(path) in tables else text
        # Unit tests (iOS test target, Rust #[cfg(test)] modules, *.test.ts) may
        # name preset hosts in assertions; app code may not. Retired hosts never.
        tests = ''
        if path.suffix == '.rs' and '#[cfg(test)]' in outside:
            outside, tests = outside.split('#[cfg(test)]', 1)
        elif 'Tests' in str(rel) or path.name.endswith('.test.ts'):
            outside, tests = '', text
        for host in sorted(set(h.lower() for h in AI_HOSTS.findall(outside))):
            errors.append(f'AI service host {host} outside the preset table in {rel}')
        for host in sorted(set(h.lower() for h in RETIRED_HOSTS.findall(tests))):
            errors.append(f'Retired AI service host {host} in {rel}')
        if re.search(r'(?:env!|option_env!)\s*\(\s*"[^\"]*(?:API_KEY|TOKEN|SECRET)', text):
            errors.append(f'Compile-time credential injection in {rel}')
        for m in KEY_SHAPES.finditer(text):
            errors.append(f'Credential-shaped literal in {rel}:{text[:m.start()].count(chr(10)) + 1}')
        for pattern, kind in ((NAMED_LITERAL, 'named credential literal'), (AUTH_LITERAL, 'authorization literal')):
            for m in pattern.finditer(text):
                if not PLACEHOLDER.search(m.group(1)):
                    errors.append(f'{kind} in {rel}:{text[:m.start()].count(chr(10)) + 1}')

    # --- Images go to an AI only on a click ---------------------------------
    # An image leaves the device only from a function a click reaches. Every
    # file that builds an image message is listed here; a new one is added on
    # purpose, with the click that leads to it (docs/AI_PROVIDERS.md).
    # screen_reading.rs: Read the screens, after a confirmation that shows the
    # pictures and the destination; it sends the confirmed ids and nothing else
    image_senders = {'src-tauri/src/vlm_client.rs', 'src-tauri/src/ai/client.rs', 'src-tauri/src/screen_reading.rs'}
    for path in sorted((root / 'src-tauri/src').rglob('*.rs')):
        rel = path.relative_to(root).as_posix()
        if rel in image_senders:
            continue
        if re.search(r'\bMsg::user_with_image\(|\bvlm_analyze_frame\(|\bvlm_analyze_frames_batch\(|Part::Image\s*\{', path.read_text()):
            errors.append(f'Image sent to an AI outside the listed senders: {rel}')
    # Read the screens has one way in: the confirmation's command. Its sender
    # and its run are private to screen_reading.rs, and no other file may
    # reach for them; lib.rs only registers the commands.
    reading_rs = (root / 'src-tauri/src/screen_reading.rs').read_text()
    need(re.search(r'^trait Reader\b', reading_rs, re.M) and not re.search(r'\bpub(?:\([a-z:]+\))?\s+trait Reader\b', reading_rs),
         'screen_reading.rs: the Reader trait must stay private')
    need(re.search(r'^async fn read_screens\(', reading_rs, re.M) is not None,
         'screen_reading.rs: the run (read_screens) must stay private to the file')
    need(re.search(r'^    struct Live;', reading_rs, re.M) is not None and not re.search(r'\bpub(?:\([a-z:]+\))?\s+struct Live\b', reading_rs),
         'screen_reading.rs: the live sender must stay private to its commands module')
    need(reading_rs.count('Msg::user_with_image(') == 1, 'screen_reading.rs: exactly one place builds an image message')
    need('vec![Msg::user_with_image(prompt.to_string(), &mime, b64)],' in reading_rs,
         'screen_reading.rs: the request is one message, the fixed prompt and the picture, and nothing else')
    need(reading_rs.count('&Live') == 1, 'screen_reading.rs: the live sender is used once, by the confirmation\'s command')
    need(reading_rs.count('delete_waiting(pool, meeting_id)') == 2,
         'screen_reading.rs: a waiting Delete is checked when the plan is made and before every picture')
    need('confirmed: Confirmed' in reading_rs and 'expect: usize' not in reading_rs,
         'Read the screens must send the confirmed ids, never a count worked out again')
    for needle, why in (
        ('reader.destination().as_ref() != Some(&named)', 'check the destination before every picture'),
        ('complete_vision_if(', 'send on the same resolved target it compared (ai::complete_vision_if)'),
        ('host_of(base_url).as_deref() == Some(host.as_str()) && to_model == model', 'compare host and model at the send'),
        ('delete_waiting(pool, meeting_id)', 'refuse while a Delete is in its undo window'),
        ('still_sendable(pool, meeting_id, id)', 're-validate each confirmed screen before sending it'),
        ('cancel.load(', 'check for Stop before every picture'),
    ):
        need(needle in reading_rs, f'Read the screens must {why}')
    need(not re.search(r'\bcomplete_vision\(', reading_rs),
         'Read the screens must not send with the unchecked complete_vision')
    prompts_rs = (root / 'src-tauri/src/screen_prompts.rs').read_text()
    need('pub fn prompt_for(kind: ScreenKind, recording: RecordingKind) -> String {' in prompts_rs,
         'The screen prompt takes the kind of screen and the type of recording and nothing else: '
         'nothing from the recording (transcript, title, app, window) may be put in it')
    need(re.search(r'screen_prompts::prompt_for\(kind, recording\)', reading_rs) is not None,
         'Read the screens must build its prompt with screen_prompts::prompt_for(kind, recording)')
    client_rs = (root / 'src-tauri/src/ai/client.rs').read_text()
    need(re.search(r'pub async fn complete_if\([^{]*\{\s*crate::entitlement::require_pro\(\)\.await\?;\s*'
                   r'let target = resolve\(kind\)\?;\s*if !allowed\(&target\.base_url, &target\.model\) \{\s*return Ok\(None\);\s*\}\s*'
                   r'run\(&target, msgs, opts\)', client_rs, re.S) is not None,
         'ai::client::complete_if must resolve once, ask `allowed` about that target, and send on the same target')
    # --- Streamed answers (ai::client::complete_stream) ------------------------
    # The same door as `complete`: the Pro gate first, one resolved target
    # (so the same consent and URL rules), then the request. The answer so
    # far goes to the window as one event from chat.rs, and is never logged.
    need(re.search(r'pub async fn complete_stream\([^{]*\{\s*crate::entitlement::require_pro\(\)\.await\?;\s*'
                   r'let target = resolve\(kind\)\?;\s*run_stream\(&target, msgs, opts, sink\)\.await\s*\}', client_rs, re.S) is not None,
         'ai::client::complete_stream must check Pro, resolve the target once and stream on that target')
    need(len(re.findall(r'\brequire_pro\(\)', client_rs)) == 3,
         'ai::client has three ways in (complete, complete_stream, complete_if) and each checks Pro')
    chat_rs = (root / 'src-tauri/src/chat.rs').read_text()
    need(len(re.findall(r'emit\(STREAM_EVENT', chat_rs)) == 1,
         'chat.rs sends the answer so far to the window in one place (chat_stream)')
    sink = re.search(r'pub fn stream_sink_until\(.*?\n\}\n', chat_rs, re.S)
    need(sink is not None and 'log::' not in sink.group(0) and 'if stop()' in sink.group(0),
         'chat::stream_sink_until never logs an answer, and stops when text was removed from a recording')
    purge_fn = re.search(r'pub async fn purge_for_meeting\(.*?\n\}\n', chat_rs, re.S)
    need(purge_fn is not None and re.search(r'PURGES\.lock\(\)\.entry\(library\)\.or_insert\(0\) \+= 1', purge_fn.group(0)) is not None,
         'chat::purge_for_meeting must count the purge, so an answer being written stops being shown and is not kept')
    need(purge_fn is not None and 'app.emit(STREAM_PURGED_EVENT, ())' in purge_fn.group(0)
         and '"chat_stream_purged"' in (root / 'src/lib/chat.ts').read_text(),
         'chat::purge_for_meeting must tell the window (chat_stream_purged), and lib/chat.ts must take the answer so far off the screen')
    ask_fn = re.search(r'\nasync fn ask_as\(.*?\n\}\n', chat_rs, re.S)
    need(ask_fn is not None
         and re.search(r'wait_for_writers\(&mut conn\)\.await\?;\s*let watch = PurgeWatch::start\(&mut conn\)\.await;', ask_fn.group(0)) is not None
         and len(re.findall(r'if watch\.purged\(\) \{\s*return Err\(PURGED_MEANWHILE\.into\(\)\);', ask_fn.group(0))) == 2
         and re.search(r'if watch\.purged\(\) \{\s*return Err\(PURGED_MEANWHILE\.into\(\)\);\s*\}\s*tx\.commit\(\)', ask_fn.group(0)) is not None,
         'chat::ask_as must not keep an answer written while text was removed: the watch starts before anything is read '
         'and is checked after the model and again before the commit')
    for path in sorted((root / 'src-tauri/src').rglob('*.rs')):
        rel = path.relative_to(root).as_posix()
        text = path.read_text()
        if rel not in ('src-tauri/src/ai/client.rs', 'src-tauri/src/ai/mod.rs', 'src-tauri/src/study.rs'):
            need(not re.search(r'\bcomplete_stream\(|\bcomplete_text_stream\(|\brun_stream\(', text),
                 f'{rel}: streamed answers go through study::StreamingCompleter (Chat and Ask), nowhere else')
    # --- Storage (space.rs, docs/STORAGE.md) -----------------------------------
    # Local file work only; a smaller picture is swapped in under the
    # redaction lock; a prune never takes the iPhone's photos; no build
    # records the screen video.
    space_rs = (root / 'src-tauri/src/space.rs').read_text()
    need(not re.search(r'\breqwest\b|\bai::|complete_text|complete_vision|https?://', space_rs),
         'space.rs measures and re-saves files on this Mac: no network and no AI call')
    need(re.search(r'let _lock = crate::redaction::lock\(\)\.await;\s*if let Shrunk::Smaller \{ before, after \} = swap_in\(', space_rs) is not None
         and len(re.findall(r'\bswap_in\(', space_rs)) == 2,
         'space.rs swaps a smaller picture in only under the redaction lock (one call, in make_smaller)')
    need('libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_SWAP)' in space_rs
         and re.search(r'pub fn swap_in\([^{]*\{\s*let done = exchange\(part, path\);', space_rs) is not None,
         'space::swap_in exchanges the two files in one step that fails when the picture is gone: a deleted picture is never written back')
    redaction_rs = (root / 'src-tauri/src/redaction.rs').read_text()
    prune_fn = re.search(r'pub async fn prune_screens\(.*?\n\}\n', redaction_rs, re.S)
    need(prune_fn is not None and "COALESCE(source_key, '') != 'sync'" in prune_fn.group(0)
         and prune_fn.group(0).find('LOCK.lock().await') < prune_fn.group(0).find('SELECT state_id')
         and 'crate::redaction::prune_screens(' in space_rs,
         "Storage removes only screens this Mac captured (never the iPhone's photos), listed under the redaction lock")
    need("status = 'running'" in space_rs and '.filter(|id| meeting_id.is_none_or(|m| m == id))' in space_rs,
         "space::remove_video removes only a real recording's folder, and not while a Strike is being cut out of its video")
    need('fn cut_picture_dirs' in space_rs and 'remove_dir_all(&cache' not in space_rs and 'remove_dir_all(cache)' not in space_rs,
         "Storage clears only its own folders in the cache folder, never the web view's cache")
    need(not re.search(r'log::\w+!\([^;]*(title|path|file_name|\.display\(\))', space_rs),
         'space.rs logs counts and sizes, never a title or a path')
    need('pub const VIDEO_RECORDING: bool = false;' in (root / 'src-tauri/src/build_info.rs').read_text(),
         'No build records the screen video (build_info::VIDEO_RECORDING)')
    # One caller in the UI: the confirmation's button
    ui_calls = []
    for path in sorted((root / 'src').rglob('*.ts*')):
        if path.name.endswith('.test.ts'):
            continue
        ui_calls += [path.relative_to(root).as_posix()] * len(re.findall(r'["\'`]read_screens["\'`]', path.read_text()))
    need(ui_calls == ['src/components/ScreenReadings.tsx'],
         f'Read the screens is invoked from one place in the UI (the confirmation), found: {ui_calls}')
    # Readers of on-screen text. What the AI read from a picture lives in the
    # same table (so every screen purge removes it) but is not captured text:
    # each reader below either leaves `screen_reading` rows out or is a purge.
    # A new file that reads the table is added here on purpose, after deciding.
    snapshot_readers = {
        'src-tauri/src/screen_reading.rs', 'src-tauri/src/meeting_links.rs', 'src-tauri/src/database.rs',
        'src-tauri/src/data_editor.rs', 'src-tauri/src/admin_commands.rs', 'src-tauri/src/redaction.rs',
        'src-tauri/src/redaction/time_range.rs',
    }
    for path in sorted((root / 'src-tauri/src').rglob('*.rs')):
        rel = path.relative_to(root).as_posix()
        if '/tests' in rel or rel.endswith('_tests.rs') or rel in snapshot_readers:
            continue
        if re.search(r'(?:FROM|JOIN)\s+text_snapshots\b', path.read_text()):
            errors.append(f'{rel} reads text_snapshots: leave out source = \'screen_reading\' (an AI\'s words), then list the file in the guard')
    for rel, needle, times in (
        ('src-tauri/src/meeting_links.rs', "COALESCE(source, '') != ?2", 1),
        ('src-tauri/src/data_editor.rs', "COALESCE(source, '') != 'screen_reading'", 2),
    ):
        text = (root / rel).read_text()
        need(text.count(needle) == times and len(re.findall(r'(?:FROM|JOIN)\s+text_snapshots\b', text)) == times,
             f'{rel}: every read of text_snapshots must leave out what the AI read from a screen')
    database_rs = (root / 'src-tauri/src/database.rs').read_text()
    need("AND COALESCE(source, '') != '{}'" in database_rs and "WHERE meeting_id = ? AND COALESCE(source, '') != 'screen_reading'" in database_rs,
         'database.rs: chat search and get_text_snapshots_by_meeting must leave what the AI read from a screen out')
    # The third read is get_latest_snapshot, by episode: a reading has none
    need(len(re.findall(r'(?:FROM|JOIN)\s+text_snapshots\b', database_rs)) == 3,
         'database.rs: a new read of text_snapshots must leave out source = \'screen_reading\'; then update this count')
    for path in sorted((root / 'src-tauri/src').rglob('*.rs')):
        rel = path.relative_to(root).as_posix()
        if rel == 'src-tauri/src/screen_reading.rs':
            continue
        # The command is named only where it is registered; the run and the
        # sender are named nowhere else (the compiler refuses them too)
        text = path.read_text()
        for m in re.finditer(r'screen_reading::(?:commands::)?(?:read_screens|Reader|Live)\b', text):
            if rel == 'src-tauri/src/lib.rs' and m.group(0) == 'screen_reading::commands::read_screens':
                continue
            errors.append(f'{rel}: {m.group(0)} (Read the screens is run only by its own command)')
        # However it is imported or aliased: the name appears once outside
        # the file, where the command is registered
        named = len(re.findall(r'\bread_screens\b', text))
        if named != (1 if rel == 'src-tauri/src/lib.rs' else 0):
            errors.append(f'{rel}: read_screens is named {named} time(s) (allowed: once, in lib.rs, to register the command)')
    lib_rs_text = (root / 'src-tauri/src/lib.rs').read_text()
    need(lib_rs_text.count('screen_reading::commands::read_screens') == 1,
         'Read the screens is registered once, as the confirmation\'s command')
    scheduler_rs = (root / 'src-tauri/src/vlm_scheduler.rs').read_text()
    need('tokio::spawn' not in scheduler_rs and 'vlm_analyze' not in scheduler_rs and 'run_loop' not in scheduler_rs,
         'The background screenshot analyzer must stay retired (no loop, no AI call in vlm_scheduler.rs)')
    need('vlm_scheduler.start()' not in (root / 'src-tauri/src/lib.rs').read_text(),
         'Startup must not start the background screenshot analyzer')
    need('queue_frame(' not in (root / 'src-tauri/src/commands/mod.rs').read_text(),
         'Screens must not be queued for an AI when they are captured')

    # --- Ask from any app (quick_note.rs, the Ask key) -----------------------
    # One question, sent only on the user's Return, through the same door
    # as the panel in the app (so the same consent and Pro gate), opened
    # only by the key and the two menu items.
    quick_rs = (root / 'src-tauri/src/quick_note.rs').read_text()
    panel_rs = (root / 'src-tauri/src/quick_note/panel.rs').read_text()
    need(len(re.findall(r'\bask_recording\(', quick_rs)) == 1 and 'crate::chat::ask_recording(' in quick_rs,
         'quick_note.rs asks through chat::ask_recording, once (the card\'s Return)')
    for text, rel in ((quick_rs, 'quick_note.rs'), (panel_rs, 'quick_note/panel.rs')):
        need(not re.search(r'\bai::|\breqwest\b|complete_if\(|complete_vision|https?://', text),
             f'{rel}: the note and Ask panel makes no AI or network request of its own')
    # What a log line in the panel may be given: the key's name, a system
    # error about the key or the main thread, or the app's own error code.
    # Never a question, an answer, a typed line or an endpoint's words,
    # passed or captured inline ({question}). A new log line is added here.
    allowed_log_args = {'', 'KEY_LABEL', 'ASK_KEY_LABEL', 'KEY_LABEL, e', 'ASK_KEY_LABEL, e', 'e', 'error_code(&e)'}
    for text, rel in ((quick_rs, 'quick_note.rs'), (panel_rs, 'quick_note/panel.rs')):
        code = text.split('#[cfg(test)]\nmod tests', 1)[0]
        need(not re.search(r'\b(?:println|eprintln|print|eprint|dbg)!\s*\(', code), f'{rel}: no print or dbg, only log lines the guard knows')
        for m in re.finditer(r'log::\w+!\(\s*("(?:[^"\\]|\\.)*")\s*(?:,\s*(.*?))?\s*\)\s*[;,]', code, re.S):
            fmt, passed = m.group(1), ' '.join((m.group(2) or '').split())
            need(not re.search(r'\{[A-Za-z_][^}]*\}', fmt), f'{rel}: a log line captures a value inline: {fmt[:70]}')
            need(passed in allowed_log_args, f'{rel}: a log line is given `{passed[:60]}` (allowed: {sorted(a for a in allowed_log_args if a)})')
            # A raw error is a system one (a key that couldn't be registered,
            # the main thread), never the reply to a question
            if re.search(r'(?:^|, )e$', passed):
                need('not available' in fmt or 'main thread' in fmt, f'{rel}: a log line is given a raw error outside the hotkey and main-thread lines: {fmt[:70]}')
        need(len(re.findall(r'log::\w+!\(', code)) == len(re.findall(r'log::\w+!\(\s*"(?:[^"\\]|\\.)*"\s*(?:,\s*.*?)?\s*\)\s*[;,]', code, re.S)),
             f'{rel}: a log line the guard could not read (keep its format string first, on the same call)')
    # Only Return sends: on_ask is defined once and called once (from the
    # field's Return), and the panel opens for a question only from open()
    need(len(re.findall(r'\bon_ask\(', quick_rs)) == 2 and 'on_ask(text);' in body_after(quick_rs, r'fn on_keep\(text: String\)'),
         'quick_note.rs: on_ask is called from on_keep (Return) and nowhere else')
    need(len(re.findall(r'\bon_keep\(', quick_rs)) == 1, 'quick_note.rs: on_keep is the field\'s Return handler and is called from nowhere else')
    need(len(re.findall(r'\bopen\(app, true\)', quick_rs)) == 1 and 'open(app, true);' in body_after(quick_rs, r'pub fn toggle_ask\('),
         'quick_note.rs: the panel opens for a question only from toggle_ask')
    need('glance: true' in quick_rs and 'fn ask_error' in quick_rs and 'fn plain_answer' in quick_rs,
         'The card asks for a short answer and shows only its own words for a failure (ask_error)')
    need(re.search(r'panel::set_caption\(&ask_error\(&e\), true\)', quick_rs),
         'A failed question shows ask_error on the card, never the endpoint\'s words')
    for path in sorted((root / 'src-tauri/src').rglob('*.rs')):
        rel = path.relative_to(root).as_posix()
        calls = len(re.findall(r'\btoggle_ask\(', path.read_text()))
        allowed = {'src-tauri/src/quick_note.rs': 2, 'src-tauri/src/menu_builder.rs': 1, 'src-tauri/src/tray_builder.rs': 1}.get(rel, 0)
        need(calls == allowed,
             f'{rel}: toggle_ask is named {calls} time(s), allowed {allowed} (the Ask panel opens only from its key and the two menu items)')
    need('setSharingType: 0usize' in panel_rs, 'The note and Ask panel asks to be left out of shared screens (NSWindowSharingNone)')
    need('drop_answer(refs);' in body_after(panel_rs, 'pub fn hide()'), 'A closed card holds no answer (panel::hide drops it)')
    live_rs = (root / 'src-tauri/src/chat/live.rs').read_text()
    other_side_body = body_after(live_rs, r'pub fn other_side\(') or ''
    need('who.len() == 2' in other_side_body and "contains('@')" in other_side_body and '{name} (likely)' in live_rs,
         'Naming the other side is only for a two-person event with a real name, and marked "(likely)" (live::other_side)')
    need('crate::quick_note::answer_purged(meeting_id);' in body_after((root / 'src-tauri/src/chat.rs').read_text(), r'pub async fn purge_for_meeting\('),
         'Purging a recording\'s chat closes an answer card about it (chat::purge_for_meeting)')

    # --- Today and Always on (docs/AUTO_RECORDING.md §10.4) -------------------
    # 3. Your day sends through the single AI gate and nothing else, and its
    #    notes go with Delete and Strike (live database and every backup).
    day_rs = (root / 'src-tauri/src/day_notes.rs').read_text()
    day_code = re.split(r'#\[cfg\(test\)\]\s*mod \w+', day_rs, maxsplit=1)[0]
    need(len(re.findall(r'\bai::client::complete\(', day_code)) == 1,
         'day_notes.rs: Your day sends through ai::client::complete, once (the click\'s completer)')
    need(not re.search(r'\b(?:reqwest|ureq|hyper|vlm_client|ai_client)\b|https?://'
                       r'|\b(?:complete_text|complete_text_stream|complete_stream|complete_vision|complete_vision_if|complete_if|run_stream)\('
                       r'|client::run\(|Msg::user_with_image\(', day_code),
         'day_notes.rs sends nothing but through ai::client::complete (and study::BackgroundCompleter for the automatic run)')
    purge_live = body_after(redaction_rs, r'pub async fn redact_ai_outputs\(') or ''
    purge_backup = body_after(redaction_rs, r'async fn purge_one_backup\(') or ''
    need('crate::day_notes::purge_for_meeting(' in purge_live and 'crate::day_notes::purge_for_meeting(' in purge_backup,
         'redaction.rs must purge Your day (day_notes::purge_for_meeting) in redact_ai_outputs and in purge_one_backup')
    need('crate::day_notes::purge_for_meeting(' in (body_after(database_rs, r'pub async fn delete_meeting\(') or ''),
         'Deleting a recording must purge the Your day made from it (DatabaseManager::delete_meeting)')
    # 4. No new URL or host in the Today and Always on modules: host names only
    #    as match patterns inside the MEETING_APPS table (nothing there is fetched).
    meeting_apps_table = ('src-tauri/src/meeting_apps.rs', r'pub static MEETING_APPS: &\[MeetingApp\] = &\[', '\n];')
    host_literal = re.compile(r'https?://[A-Za-z0-9\[]|\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:com|us|io|net|org|ai|app|gg|tv|me|co|dev|live|so)\b(?!\s*\()', re.I)
    for rel in ('src-tauri/src/autorecord.rs', 'src-tauri/src/always_on.rs', 'src-tauri/src/meeting_apps.rs'):
        text = table_block(root, meeting_apps_table)[0] if rel == meeting_apps_table[0] else (root / rel).read_text()
        code = re.split(r'#\[cfg\(test\)\]\s*mod \w+', text, maxsplit=1)[0]
        for lit in rust_strings(code):
            m = host_literal.search(lit)
            if m:
                errors.append(f'{rel}: a URL or host ({m.group(0)}) outside the MEETING_APPS table')
    _, apps_block = table_block(root, meeting_apps_table)
    need(apps_block is not None and 'meet.google.com' in apps_block, 'meeting_apps.rs: the MEETING_APPS table is missing')

    # --- Bundled environment files; watch app ------------------------------
    for name in ('tauri.conf.json', 'tauri.mas.conf.json'):
        config = json.loads((root / 'src-tauri' / name).read_text())
        resources = config.get('bundle', {}).get('resources', [])
        values = list(resources.keys()) + list(resources.values()) if isinstance(resources, dict) else resources
        for value in values:
            need(not any(part.startswith('.env') for part in Path(value).parts), f'Environment file bundled by {name}')
            if any(c in value for c in '*?['):
                need(not any(p.name.startswith('.env') for p in (root / 'src-tauri').glob(value)), f'Resource glob includes an environment file in {name}')
    project = (root / 'ios/project.yml').read_text()
    need(not re.search(r'path:\s*[\"\']?[^\n]*\.env', project), 'iOS resources must not include an environment file')
    # The Apple Watch app records and hands audio to the iPhone only: no network AI or speech service in it,
    # including ios/Shared, which the watch target compiles too (project.yml NoFrictionWatch sources)
    for path in sorted((root / 'ios/NoFrictionWatch').rglob('*.swift')) + sorted((root / 'ios/Shared').rglob('*.swift')):
        text = path.read_text()
        need(not re.search(r'\b(?:URLSession|URLRequest|NWConnection|SFSpeechRecognizer|SpeechAnalyzer)\b', text), f'Watch app must not make network or speech requests: {path.relative_to(root)}')
    # 2. The iPhone widget extension (docs/AUTO_RECORDING.md §7.6, §10.4): the
    #    Live Activity and the Control Center controls only draw; their intents
    #    run in the app. No network and no AI client, in its code or the
    #    intents file it shares with the app.
    widget_files = sorted((root / 'ios/NoFrictionWidgets').rglob('*.swift')) + [root / 'ios/Shared/RecordingActivity.swift']
    need(len(widget_files) > 1 and widget_files[-1].exists(), 'iPhone widget extension sources missing (ios/NoFrictionWidgets)')
    widget_forbidden = re.compile(r'\b(?:URLSession\w*|URLRequest|NSURLConnection|NWConnection|NWListener|NWBrowser|NWEndpoint'
                                  r'|AIClient|AIEndpoint|AISettings|AIProvider|MeetingAI|ChatAI|NotesAI|StudyAI|liveComplete)\b')
    for path in widget_files:
        if path.exists():
            need(not widget_forbidden.search(path.read_text()),
                 f'iPhone widget extension must not use network APIs or the AI client: {path.relative_to(root)}')
    need(re.search(r'NoFrictionWidgets:\s*\n\s*type:\s*app-extension', project), 'iOS project must define the NoFrictionWidgets extension')
    widgets_block = project.split('NoFrictionWidgets:\n', 1)[-1].split('\n\n', 1)[0]
    need(not re.search(r'com\.apple\.developer\.networking|network', widgets_block, re.I),
         'iPhone widget extension must not request network entitlements')
    # 1. The watch widget extension (complication, §8.6) gets the watch rule
    for path in (root / 'ios/NoFrictionWatchWidgets').rglob('*.swift'):
        text = path.read_text()
        need(not re.search(r'\b(?:URLSession|URLRequest|NWConnection|SFSpeechRecognizer|SpeechAnalyzer)\b', text),
             f'Watch widget extension must not make network or speech requests: {path.relative_to(root)}')
    # The screen-capture broadcast extension (docs/SCREEN_CAPTURE_IOS.md) sees
    # everything on screen: it writes to the App Group container and nothing
    # else. No network API of any kind, in its code or the code it shares.
    broadcast_files = [p for folder in ('ios/NoFrictionBroadcast', 'ios/ScreenCaptureShared')
                       for p in (root / folder).rglob('*.swift')]
    need(broadcast_files, 'Broadcast extension sources missing (ios/NoFrictionBroadcast)')
    for path in broadcast_files:
        text = path.read_text()
        need(not BROADCAST_NETWORK.search(text), f'Broadcast extension must not use network APIs: {path.relative_to(root)}')
    need(re.search(r'NoFrictionBroadcast:\s*\n\s*type:\s*app-extension', project), 'iOS project must define the NoFrictionBroadcast extension')
    ext_block = project.split('NoFrictionBroadcast:\n', 1)[-1].split('\n\n', 1)[0]
    need(not re.search(r'com\.apple\.developer\.networking|network', ext_block, re.I), 'Broadcast extension must not request network entitlements')
    return errors

def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parent.parent)
    args = parser.parse_args()
    errors = audit(args.root.resolve())
    print(json.dumps({'status': 'FAIL' if errors else 'PASS',
                      'policy': 'Apple/custom AI with curated presets (OpenRouter with its sign-in, OpenAI, Anthropic, Meta Muse, xAI, Mistral) as UI data only; '
                                'no bundled keys, no default provider, no startup network, network only on explicit clicks, provider hosts only in the preset tables; local transcription',
                      'presets': list(CURATED), 'errors': errors}))
    return bool(errors)

if __name__ == '__main__':
    sys.exit(main())
