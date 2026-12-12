#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Farmers Hub shop fix.

1. Finds the live database and its product table by inspecting every candidate
   file: it lists each database's tables, picks the newest database that has a
   table whose name contains "product", then resolves the seller, active-flag
   and image columns from that table's real schema. Nothing is hard-coded.
2. Backs up the database, appn.py and models.py with a timestamp.
3. Prints the row counts, unpublishes (active flag off) only seller 2's
   listings that are active and have an image. No row is deleted. Re-running
   is safe: nothing left to unpublish the second time.
4. Ranks approved matches first in the market. The order is taken from the
   match_level value the API itself returns for each product (serialized first,
   then sorted), so it can never disagree with what the response shows.
5. py_compile, restart the backend process that owns the API port (same argv,
   same cwd, same environment), then require the public market endpoint to
   answer 200 with JSON within 60 seconds. Anything wrong -> restore both
   files, relaunch, print ROLLED BACK.
"""
import os
import sys
import json
import time
import shutil
import signal
import sqlite3
import subprocess

TS = time.strftime('%Y%m%d-%H%M%S')
LOG = '/tmp/plant-restart.log'
MARKET = 'https://api.altaharer.tech/api/v1/market/products?per_page=6'
UA = 'okhttp/4.12.0'
API_PORT = 5010

# No arguments: the full cleanup (unpublish seller 2's published listings,
# patch the market ordering, restart). --hide-seller N: hide every listing of
# one seller, no code change, no restart, no backup.
ARGS = sys.argv[1:]
HIDE = None
if ARGS:
    if len(ARGS) == 2 and ARGS[0] == '--hide-seller' and ARGS[1].isdigit():
        HIDE = int(ARGS[1])
    else:
        print('usage: fh_shop_fix.py [--hide-seller SELLER_ID]')
        sys.exit(2)


def sh(cmd):
    p = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    return (p.stdout + p.stderr).strip()


def pids_for(pattern):
    out = sh("pgrep -f '%s'" % pattern)
    return [int(x) for x in out.split() if x.isdigit()]


def ppid_of(pid):
    try:
        st = open('/proc/%d/stat' % pid).read()
        return int(st.rsplit(')', 1)[1].split()[1])
    except Exception:
        return None


def cwd_of(pid):
    try:
        c = os.readlink('/proc/%d/cwd' % pid)
    except Exception:
        return None
    if c.endswith(' (deleted)'):
        c = c[:-10]
    return c


def cmdline_of(pid):
    try:
        raw = open('/proc/%d/cmdline' % pid, 'rb').read()
    except Exception:
        return None
    parts = [p.decode('utf-8', 'replace') for p in raw.split(b'\0') if p]
    return parts or None


def environ_of(pid):
    try:
        raw = open('/proc/%d/environ' % pid, 'rb').read()
    except Exception:
        return None
    env = {}
    for item in raw.split(b'\0'):
        if b'=' in item:
            k, v = item.split(b'=', 1)
            env[k.decode('utf-8', 'replace')] = v.decode('utf-8', 'replace')
    return env or None


def listening_ports():
    """pid -> [ports] for every process listening on a TCP port."""
    res = {}
    for line in sh('ss -ltnp 2>/dev/null').splitlines():
        if 'pid=' not in line:
            continue
        port = None
        for tok in line.split():
            if ':' in tok and tok.rsplit(':', 1)[-1].isdigit():
                port = int(tok.rsplit(':', 1)[-1])
                break
        for chunk in line.split('pid=')[1:]:
            digits = ''
            for ch in chunk:
                if ch.isdigit():
                    digits += ch
                else:
                    break
            if digits:
                res.setdefault(int(digits), []).append(port)
    return res


def pick_pid(procs, app, ports):
    """The process to restart: the one owning the API port first, then any
    listening process, then the working directory, then wsgi_prod. Within a
    match it takes the root of the group, so a worker is never restarted."""
    match = [p for p in procs if API_PORT in (ports.get(p) or [])]
    if not match:
        match = [p for p in procs if p in ports]
    if not match:
        match = [p for p in procs if cwd_of(p) == app]
    if not match:
        match = [p for p in procs if 'wsgi_prod' in ' '.join(cmdline_of(p) or [])]
    if not match:
        return None
    match.sort()
    parents = set(match)
    roots = [p for p in match if ppid_of(p) not in parents]
    return (roots or match)[0]


def ro(db):
    return sqlite3.connect('file:%s?mode=ro' % db, uri=True)


def tables_of(db):
    try:
        con = ro(db)
        rows = con.execute("select name from sqlite_master where type='table' "
                           "order by name").fetchall()
        con.close()
        return [r[0] for r in rows]
    except Exception as e:
        return ['<error: %s>' % e]


def columns_of(db, table):
    try:
        con = ro(db)
        rows = con.execute('pragma table_info("%s")' % table.replace('"', '""')).fetchall()
        con.close()
        return [(r[1], (r[2] or '').upper()) for r in rows]
    except Exception:
        return []


def q(db, sql):
    con = ro(db)
    try:
        return con.execute(sql).fetchone()[0]
    finally:
        con.close()


# ---------------- 1. find the database, its table and its columns ----------------
procs = []
for pat in ('wsgi_prod', 'plant-venv', 'appn'):
    for pid in pids_for(pat):
        if pid not in procs:
            procs.append(pid)

PORTS = listening_ports()
print('processes seen: %s' % procs)
for pid in procs:
    print('  pid %d ppid=%s ports=%s cwd=%s cmd=%s'
          % (pid, ppid_of(pid), PORTS.get(pid) or '-', cwd_of(pid),
             ' '.join(cmdline_of(pid) or [])))

cands = []
for pid in procs:
    c = cwd_of(pid)
    if c:
        cands.append(os.path.join(c, 'plant_disease.db'))
cands.append('/home/hussein/plant-disease/backend/plant_disease.db')
found = sh("find /home/hussein -maxdepth 4 -name 'plant_disease.db' "
           "-not -path '*replaced*' -not -path '*/old/*' -not -path '*/v3/*' 2>/dev/null")
for line in found.splitlines():
    if line.strip():
        cands.append(line.strip())

seen = set()
uniq = []
for c in cands:
    r = os.path.realpath(c) if c else c
    if r in seen:
        continue
    seen.add(r)
    uniq.append(c)

qualify = []
for c in uniq:
    if not os.path.exists(c):
        print('CANDIDATE %s exists=False' % c)
        continue
    tbls = tables_of(c)
    mt = os.path.getmtime(c)
    print('CANDIDATE %s exists=True size=%d mtime=%s'
          % (c, os.path.getsize(c), time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(mt))))
    print('  tables: %s' % (', '.join(tbls) if tbls else '-'))
    hit = [t for t in tbls if 'product' in t.lower()]
    if hit:
        qualify.append((mt, c, hit))

if not qualify:
    print('STOP: no candidate database has a table whose name contains "product", nothing changed')
    sys.exit(1)

qualify.sort(reverse=True)
if len(qualify) > 1:
    print('WARNING: %d databases qualify, taking the newest mtime: %s'
          % (len(qualify), qualify[0][1]))
    for mt, c, hit in qualify:
        print('  qualifies %s tables=%s mtime=%s'
              % (c, ','.join(hit), time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(mt))))

MT, DB, HIT = qualify[0]
APP = os.path.dirname(DB)
TABLE = 'product' if 'product' in HIT else ('products' if 'products' in HIT else HIT[0])
print('PICKED database %s (mtime %s)' % (DB, time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(MT))))
print('PICKED table %s' % TABLE)

COLS = columns_of(DB, TABLE)
print('columns: %s' % ', '.join('%s %s' % (n, t) for n, t in COLS))
if not COLS:
    print('STOP: could not read the columns of %s, nothing changed' % TABLE)
    sys.exit(1)

names = [n for n, t in COLS]
types = dict(COLS)
lower = {n.lower(): n for n in names}

SELLER = None
for n in names:
    ln = n.lower()
    if 'seller' in ln and (ln == 'seller' or ln.endswith('_id') or ln.endswith('id')):
        SELLER = n
        break

ACTIVE = None
for pref in ('is_active', 'active', 'is_enabled', 'enabled', 'is_published', 'published'):
    if pref in lower:
        ACTIVE = lower[pref]
        break
if not ACTIVE:
    for n in names:
        ln = n.lower()
        if ('active' in ln or 'enabled' in ln or 'published' in ln) and 'ingredient' not in ln:
            ACTIVE = n
            break

IMGS = [n for n in names if n.lower() in ('image_url', 'thumbnail_url')]
if not IMGS:
    IMGS = [n for n in names if 'image' in n.lower() or 'thumb' in n.lower()]

print('resolved seller column: %s' % SELLER)
print('resolved active column: %s (%s)' % (ACTIVE, types.get(ACTIVE, '?')))
print('resolved image columns: %s' % (', '.join(IMGS) if IMGS else 'NONE'))
if not SELLER or not ACTIVE or not IMGS:
    print('STOP: could not resolve the seller, active or image column, nothing changed')
    sys.exit(1)

ATYPE = types.get(ACTIVE, '')


def values_of(col):
    con = ro(DB)
    try:
        return [r[0] for r in con.execute(
            'select distinct "%s" from "%s" limit 30' % (col, TABLE)).fetchall()]
    finally:
        con.close()


vals = values_of(ACTIVE)
print('distinct %s values: %s' % (ACTIVE, vals))
OFF = ON = None
if 'INT' in ATYPE or 'BOOL' in ATYPE or all(isinstance(v, int) for v in vals if v is not None):
    ON, OFF = 1, 0
else:
    for v in vals:
        if v is None:
            continue
        sv = str(v).strip().lower()
        if sv in ('0', 'false', 'f', 'no', 'n', 'inactive', 'hidden', 'draft', 'off'):
            OFF = v
        elif sv in ('1', 'true', 't', 'yes', 'y', 'active', 'published', 'on'):
            ON = v

print('active on=%r off=%r' % (ON, OFF))
if ON is None or OFF is None:
    print('STOP: could not work out the on/off values of %s, nothing changed' % ACTIVE)
    sys.exit(1)

TOTAL = q(DB, 'select count(*) from "%s"' % TABLE)
SELLER_ON = q(DB, 'select count(*) from "%s" where "%s"=2 and "%s"=%r'
              % (TABLE, SELLER, ACTIVE, ON))
IMG_COND = ' or '.join(["coalesce(trim(\"%s\"),'')<>''" % c for c in IMGS])
SELLER_VIS = q(DB, 'select count(*) from "%s" where "%s"=2 and "%s"=%r and (%s)'
               % (TABLE, SELLER, ACTIVE, ON, IMG_COND))
MARKET_VIS = q(DB, 'select count(*) from "%s" where "%s"=%r and (%s)'
               % (TABLE, ACTIVE, ON, IMG_COND))
print('rows total=%d seller2_active=%d seller2_visible=%d market_visible=%d'
      % (TOTAL, SELLER_ON, SELLER_VIS, MARKET_VIS))

if TOTAL < 2000:
    print('STOP: %s holds only %d rows, this does not look like the live shop, nothing changed'
          % (TABLE, TOTAL))
    sys.exit(1)

# ---------------- hide one seller and stop -------------
if HIDE is not None:
    con = ro(DB)
    rows = con.execute('select id, name, price, image_url, thumbnail_url, "%s" '
                       'from "%s" where "%s"=? order by id'
                       % (ACTIVE, TABLE, SELLER), (HIDE,)).fetchall()
    con.close()
    if not rows:
        print('STOP: seller %d has no rows in %s, nothing changed' % (HIDE, TABLE))
        sys.exit(1)
    live = [r for r in rows if r[5] == ON]
    print('seller %d: %d row(s), %d active' % (HIDE, len(rows), len(live)))
    for r in rows:
        has_img = any((v or '').strip() for v in r[3:5])
        print('  id=%s name=%s price=%s active=%s image=%s'
              % (r[0], r[1], r[2], r[5], 'yes' if has_img else 'no'))
    if not live:
        print('STOP: seller %d has no active rows, nothing changed' % HIDE)
        sys.exit(0)
    con = sqlite3.connect(DB)
    cur = con.cursor()
    cur.execute('update "%s" set "%s"=? where "%s"=? and "%s"=?'
                % (TABLE, ACTIVE, SELLER, ACTIVE), (OFF, HIDE, ON))
    con.commit()
    n = cur.rowcount
    ids = [str(r[0]) for r in live]
    after_active = cur.execute('select count(*) from "%s" where "%s"=? and "%s"=?'
                               % (TABLE, SELLER, ACTIVE), (HIDE, ON)).fetchone()[0]
    after_market = cur.execute('select count(*) from "%s" where "%s"=? and (%s)'
                               % (TABLE, ACTIVE, IMG_COND), (ON,)).fetchone()[0]
    after_total = cur.execute('select count(*) from "%s"' % TABLE).fetchone()[0]
    con.close()
    print('HID %d row(s) for seller %d' % (n, HIDE))
    print('after: seller %d active=%d, market visible=%d, rows total=%d'
          % (HIDE, after_active, after_market, after_total))
    print('REVERSE: sqlite3 %s "update %s set %s=%r where %s=%d and id in (%s)"  -- %d row(s)'
          % (DB, TABLE, ACTIVE, ON, SELLER, HIDE, ','.join(ids), n))
    sys.exit(0)

PID = pick_pid(procs, APP, PORTS)
if not PID:
    print('STOP: found %s but no process I can tie to %s, nothing changed' % (DB, APP))
    sys.exit(1)

CMDLINE = cmdline_of(PID)
ENV = environ_of(PID)
if not CMDLINE:
    print('STOP: cannot read the command line of pid %d, nothing changed' % PID)
    sys.exit(1)

APPN = os.path.join(APP, 'appn.py')
MODELS = os.path.join(APP, 'models.py')
for f in (APPN, MODELS):
    if not os.path.exists(f):
        print('STOP: %s is missing, nothing changed' % f)
        sys.exit(1)

print('APP    %s' % APP)
print('PID    %d  ports=%s  %s' % (PID, PORTS.get(PID) or '-', ' '.join(CMDLINE)))
print('env    %s' % ('captured %d vars from the running process' % len(ENV) if ENV else 'NOT captured'))

# ---------------- 2. backups ----------------
BAK = DB + '.bak-' + TS
shutil.copy2(DB, BAK)
shutil.copy2(APPN, APPN + '.bak-' + TS)
shutil.copy2(MODELS, MODELS + '.bak-' + TS)
print('BACKUP %s (%d bytes)' % (BAK, os.path.getsize(BAK)))
print('BACKUP %s.bak-%s and %s.bak-%s' % (APPN, TS, MODELS, TS))
print('ROLLBACK: cp -a %s %s; cp -a %s.bak-%s %s; cp -a %s.bak-%s %s; kill %d'
      % (BAK, DB, APPN, TS, APPN, MODELS, TS, MODELS, PID))

# ---------------- 3. unpublish ----------------
con = sqlite3.connect(DB)
cur = con.cursor()
cur.execute('update "%s" set "%s"=? where "%s"=2 and "%s"=? and (%s)'
            % (TABLE, ACTIVE, SELLER, ACTIVE, IMG_COND), (OFF, ON))
con.commit()
print('UNPUBLISHED %d' % cur.rowcount)
print('AFTER  rows total=%d seller2_active=%d seller2_visible=%d market_visible=%d'
      % (cur.execute('select count(*) from "%s"' % TABLE).fetchone()[0],
         cur.execute('select count(*) from "%s" where "%s"=2 and "%s"=?'
                     % (TABLE, SELLER, ACTIVE), (ON,)).fetchone()[0],
         cur.execute('select count(*) from "%s" where "%s"=2 and "%s"=? and (%s)'
                     % (TABLE, SELLER, ACTIVE, IMG_COND), (ON,)).fetchone()[0],
         cur.execute('select count(*) from "%s" where "%s"=? and (%s)'
                     % (TABLE, ACTIVE, IMG_COND), (ON,)).fetchone()[0]))
con.close()

# ---------------- 4. rank approved matches first ----------------
A1 = """    else:
        total = q.count()
        products = q.offset((page - 1) * per_page).limit(per_page).all()"""
B1 = """    else:
        # [RANK-MATCH] الترتيب على match_level بعد التحويل، لأنه القيمة اللي بيرجّعها الرد نفسه
        _all = q.limit(5000).all()
        _dist = _seller_distances(_all, lat, lng)
        _best = _compute_best_per_master()
        _items = [_market_item(p, _best, _dist.get(p.seller_id)) for p in _all]
        _items.sort(key=lambda d: d.get('match_level') or 0, reverse=True)
        total = len(_items)
        return success({
            'products': _items[(page - 1) * per_page: page * per_page],
            'total': total,
            'page': page,
            'per_page': per_page,
            'has_more': (page * per_page) < total,
            'geo': {'location_received': lat is not None and lng is not None,
                    'candidates_total': None, 'unlocated_total': None,
                    'nearest_km': None},
        })"""

A2 = """    offers = q.order_by(
        Product.ranking_score.desc(), Product.created_at.desc()
    ).all()
    best_per_master = _compute_best_per_master()

    return success({
        'offers': [
            _product_dict_public(
                p, is_group_best=(best_per_master.get(p.master_id) == p.id)
            )
            for p in offers
        ],
        'total': len(offers),
    })"""
B2 = """    offers = q.order_by(
        Product.ranking_score.desc(), Product.created_at.desc()
    ).all()
    best_per_master = _compute_best_per_master()
    _items = [_market_item(p, best_per_master, None) for p in offers]
    _items.sort(key=lambda d: d.get('match_level') or 0, reverse=True)

    return success({
        'offers': _items,
        'total': len(_items),
    })"""

A3 = """    else:
        boxes.sort(key=lambda b: (b['offers_count'], b['name'] or ''), reverse=True)"""
B3 = """    else:
        # [RANK-MATCH] صندوق فيه منتج معتمد يظهر فوق صندوق نفس المادة الفعالة بس
        for b in boxes:
            _ids = b.get('product_ids') or []
            b['match_level'] = _lvl(by_id[_ids[0]]) if _ids and _ids[0] in by_id else 0
        boxes.sort(key=lambda b: (b.get('match_level') or 0, b['offers_count'],
                                  b['name'] or ''), reverse=True)"""

A4 = "def _market_search_ranked(q, search, page, per_page):"
B4 = """def _lvl(p):
    try:
        return _match_level(p)
    except Exception:
        return 0


def _market_search_ranked(q, search, page, per_page):"""

A5 = "def get_market_groups(products=None):"
B5 = "def get_market_groups(products=None, key_fn=None):"

A6 = "        items.sort(key=lambda x: (x.ranking_score or 0.0), reverse=True)"
B6 = "        items.sort(key=key_fn or (lambda x: (x.ranking_score or 0.0,)), reverse=True)"

A7 = "    raw_groups = get_market_groups(products)"
B7 = ("    raw_groups = get_market_groups(products, key_fn=lambda p: (\n"
      "        _lvl(p), p.ranking_score or 0.0, p.created_at or datetime.min))")


# The previous version of this script left its own text in these three places.
# Undo them first so the anchors below always match, whether the file is
# untouched or still carries the earlier edit.
ORIG_A1 = """    else:
        total = q.count()
        products = q.offset((page - 1) * per_page).limit(per_page).all()"""
V1_A1 = """    else:
        _r = q.limit(5000).all()
        _r.sort(key=lambda p: (_lvl(p), p.ranking_score or 0.0, p.created_at or datetime.min), reverse=True)
        total = len(_r)
        products = _r[(page - 1) * per_page: page * per_page]"""
ORIG_A2 = """    offers = q.order_by(
        Product.ranking_score.desc(), Product.created_at.desc()
    ).all()"""
V1_A2 = """    offers = q.all()
    offers.sort(key=lambda p: (_lvl(p), p.ranking_score or 0.0, p.created_at or datetime.min), reverse=True)"""
ORIG_A7 = "    raw_groups = get_market_groups(products)"
V1_A7 = ("    raw_groups = get_market_groups(products, key_fn=lambda p: "
         "(_lvl(p), p.ranking_score or 0.0, p.created_at or datetime.min))")


def revert(path, pairs):
    text = open(path, encoding='utf-8').read()
    n = 0
    for old, new in pairs:
        if old in text:
            text = text.replace(old, new, 1)
            n += 1
    open(path, 'w', encoding='utf-8').write(text)
    print('reverted %s (%d earlier change(s))' % (path, n))


def patch(path, pairs):
    text = open(path, encoding='utf-8').read()
    changed = 0
    for old, new in pairs:
        if new in text:
            continue
        if old not in text:
            print('PATCH FAILED in %s: anchor not found' % path)
            return False
        text = text.replace(old, new, 1)
        changed += 1
    open(path, 'w', encoding='utf-8').write(text)
    print('patched %s (%d change(s))' % (path, changed))
    return True


def restore_code():
    shutil.copy2(APPN + '.bak-' + TS, APPN)
    shutil.copy2(MODELS + '.bak-' + TS, MODELS)


revert(APPN, [(V1_A1, ORIG_A1), (V1_A2, ORIG_A2), (V1_A7, ORIG_A7)])

if not (patch(APPN, [(A1, B1), (A2, B2), (A3, B3), (A4, B4), (A7, B7)])
        and patch(MODELS, [(A5, B5), (A6, B6)])):
    restore_code()
    print('files restored, nothing restarted')
    sys.exit(1)

compile_err = sh('cd %s && %s -m py_compile appn.py models.py' % (APP, sys.executable))
if compile_err:
    restore_code()
    print('COMPILE FAILED: %s' % compile_err)
    print('files restored, nothing restarted')
    sys.exit(1)
print('compile OK')

# ---------------- 5. restart + verify ----------------
def market():
    out = sh("curl -s -m 20 -o /tmp/fhm.json -w '%{http_code}' -A " + UA + " '" + MARKET + "'")
    body = ''
    try:
        body = open('/tmp/fhm.json', encoding='utf-8').read()
    except Exception:
        pass
    data = None
    try:
        data = json.loads(body)
    except Exception:
        pass
    return out.strip(), data, body


def stop(pid):
    try:
        os.kill(pid, signal.SIGTERM)
    except Exception:
        return
    for _ in range(40):
        if not os.path.exists('/proc/%d' % pid):
            return
        time.sleep(0.5)


def launch():
    log = open(LOG, 'ab')
    p = subprocess.Popen(CMDLINE, cwd=APP, env=ENV, stdout=log, stderr=log,
                         stdin=subprocess.DEVNULL, start_new_session=True)
    print('relaunched pid %d: %s' % (p.pid, ' '.join(CMDLINE)))
    return p.pid


def wait_healthy(seconds=60):
    deadline = time.time() + seconds
    last = ('', None, '')
    while time.time() < deadline:
        last = market()
        if last[0] == '200' and isinstance(last[1], dict):
            return last
        time.sleep(3)
    return last


def kill_tree(pid):
    kids = [p for p in procs if p != pid and ppid_of(p) == pid]
    stop(pid)
    for k in kids:
        stop(k)


print('stopping pid %d' % PID)
kill_tree(PID)
NEWPID = launch()
code, data, body = wait_healthy()
alive = os.path.exists('/proc/%d' % NEWPID)

if code != '200' or not isinstance(data, dict) or not alive:
    print('MARKET CHECK FAILED code=%s relaunched_alive=%s body=%s'
          % (code, alive, body[:300]))
    restore_code()
    stop(NEWPID)
    NEWPID = launch()
    code2, data2, _ = wait_healthy(60)
    print('after rollback: code=%s total=%s' % (code2, (data2 or {}).get('total')))
    print('ROLLED BACK appn.py and models.py and relaunched. The database unpublish is kept;')
    print('the ROLLBACK line above restores it too.')
    sys.exit(1)

print('relaunched pid %d alive=%s' % (NEWPID, alive))
print('market total=%s' % data.get('total'))
LV = [p.get('match_level') or 0 for p in data.get('products', [])]
print('ORDER (id,level,price) %s' % [(p.get('id'), p.get('match_level'), p.get('price'))
                                     for p in data.get('products', [])])
print('level sequence %s -> %s'
      % (LV, 'non-increasing (good)' if all(LV[i] >= LV[i + 1] for i in range(len(LV) - 1))
         else 'NOT SORTED'))
print('DONE')
