import pathlib, re, sys
port = sys.argv[1]
p = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else '/home/cmux/.codex/config.toml')
lines = p.read_text().splitlines() if p.exists() else []
header = re.compile(r'\s*\[\s*([^\]]+?)\s*\]\s*(#.*)?$')
tables = {'features': {'apps': 'false', 'plugins': 'false', 'remote_plugin': 'false'}, 'analytics': {'enabled': 'false'}}
root = {'model': '"stub-model"', 'model_provider': '"journeystub"', 'chatgpt_base_url': '"http://127.0.0.1:' + port + '/backend-api/"'}
def assigns(line, keys):
    m = re.match(r'\s*([A-Za-z0-9_-]+)\s*=', line)
    return bool(m) and m.group(1) in keys
out, table, seen = [], None, set()
for line in lines:
    m = header.match(line)
    if m:
        table = m.group(1)
        if table == 'model_providers.journeystub':
            continue
        out.append(line)
        if table in tables and table not in seen:
            seen.add(table)
            out += [k + ' = ' + v for k, v in tables[table].items()]
        continue
    if table == 'model_providers.journeystub' or assigns(line, {**root, 'profile': ''} if table is None else tables.get(table, {})):
        continue
    out.append(line)
out = [k + ' = ' + v for k, v in root.items()] + out
for name in tables:
    if name not in seen:
        out += ['', '[' + name + ']'] + [k + ' = ' + v for k, v in tables[name].items()]
out += ['', '[model_providers.journeystub]', 'name = "journey stub"', 'base_url = "http://127.0.0.1:' + port + '/v1"',
        'wire_api = "responses"', 'requires_openai_auth = true']
p.parent.mkdir(parents=True, exist_ok=True)
p.write_text('\n'.join(out) + '\n')
print('stub-ready')
