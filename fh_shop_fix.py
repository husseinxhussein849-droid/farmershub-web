#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Farmers Hub shop fix.

1. Backs up plant_disease.db, appn.py and models.py with a timestamp.
2. Prints before counts, unpublishes (is_active=0) only seller 2's active
   listings that have an image (the ones farmers can see). No row deleted.
3. Prints after counts.
4. Ranks approved matches first in the market: match level (2 = approved
   book product, 1 = partial, 0 = same active ingredient only), then ranking
   score, then newest. Patched in the flat list, inside each group box, and
   in the group call.
5. py_compile, restart the hand-started wsgi_prod.py process, then require
   the public market endpoint to answer 200 with JSON within 60s.
   Anything wrong -> restore both files, relaunch, print ROLLED BACK.
Safe to re-run.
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


def sh(cmd):
    p = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    return (p.stdout + p.stderr).strip()


def pids_for(pattern):
    out = sh("pgrep -f '%s'" % pattern)
    return [int(x) for x in out.split() if x.isdigit()]


def cwd_of(pid):
    try:
        return os.readlink('/proc/%d/cwd' % pid)
    except Exception:
        return None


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


def db_open_by(pid):
    out = sh('ls -l /proc/%d/fd 2>/dev/null' % pid)
    for line in out.splitlines():
        if 'plant_disease.db' in line and '->' in line:
            return line.split('->')[-1].strip()
    return None


def product_count(db):
    try:
        con = sqlite3.connect('file:%s?mode=ro' % db, uri=True)
        n = con.execute('select count(*) from products').fetchone()[0]
        con.close()
        return n
    except Exception:
        return -1


# ---------------- 1. find the app, its process and its database ----------------
procs = []
for pat in ('wsgi_prod', 'plant-venv', 'appn'):
    for pid in pids_for(pat):
        if pid not in procs:
            procs.append(pid)

APP = DB = PID = None
for pid in procs:
    d = db_open_by(pid)
    if d and os.path.exists(d) and product_count(d) > 2000:
        APP, DB, PID = cwd_of(pid), d, pid
        break

if not DB:
    cands = [cwd_of(p) for p in procs] + ['/home/hussein/plant-disease/backend']
    for a in cands:
        d = os.path.join(a or '/x', 'plant_disease.db')
        if os.path.exists(d) and product_count(d) > 2000:
            APP, DB = a, d
            if not PID and procs:
                PID = procs[0]
            break

if not DB or not APP:
    print('STOP: could not find the app database, nothing changed')
    print('processes seen: %s' % procs)
    sys.exit(1)

if not PID:
    print('STOP: found %s but no running wsgi_prod process to restart, nothing changed' % DB)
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
print('DB     %s (%d products)' % (DB, product_count(DB)))
print('PID    %d  %s' % (PID, ' '.join(CMDLINE)))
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

# ---------------- 3. counts + unpublish ----------------
IMG = "(coalesce(trim(image_url),'')<>'' or coalesce(trim(thumbnail_url),'')<>'')"
SELLER = "seller_id=2 and is_active=1 and " + IMG
MARKET_VIS = "is_active=1 and " + IMG

con = sqlite3.connect(DB)
cur = con.cursor()


def count(where):
    return cur.execute('select count(*) from products where ' + where).fetchone()[0]


def state():
    return 'total=%d s2_active=%d s2_visible=%d market=%d' % (
        cur.execute('select count(*) from products').fetchone()[0],
        count('seller_id=2 and is_active=1'),
        count(SELLER),
        count(MARKET_VIS))


print('BEFORE ' + state())
cur.execute('update products set is_active=0 where ' + SELLER)
con.commit()
print('UNPUBLISHED %d' % cur.rowcount)
print('AFTER  ' + state())
con.close()

# ---------------- 4. rank approved matches first ----------------
KEY = "lambda p: (_lvl(p), p.ranking_score or 0.0, p.created_at or datetime.min)"

A1 = """        total = q.count()
        products = q.offset((page - 1) * per_page).limit(per_page).all()"""
B1 = """        _r = q.limit(5000).all()
        _r.sort(key=%s, reverse=True)
        total = len(_r)
        products = _r[(page - 1) * per_page: page * per_page]""" % KEY

A2 = """    offers = q.order_by(
        Product.ranking_score.desc(), Product.created_at.desc()
    ).all()"""
B2 = """    offers = q.all()
    offers.sort(key=%s, reverse=True)""" % KEY

A3 = "    raw_groups = get_market_groups(products)"
B3 = "    raw_groups = get_market_groups(products, key_fn=%s)" % KEY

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


def patch(path, pairs):
    text = open(path, encoding='utf-8').read()
    changed = 0
    for old, new in pairs:
        if new in text:
            continue
        if old not in text:
            print('PATCH FAILED in %s' % path)
            return False
        text = text.replace(old, new, 1)
        changed += 1
    open(path, 'w', encoding='utf-8').write(text)
    print('patched %s (%d change(s))' % (path, changed))
    return True


def restore_code():
    shutil.copy2(APPN + '.bak-' + TS, APPN)
    shutil.copy2(MODELS + '.bak-' + TS, MODELS)


if not (patch(APPN, [(A1, B1), (A2, B2), (A3, B3), (A4, B4)])
        and patch(MODELS, [(A5, B5), (A6, B6)])):
    restore_code()
    print('files restored, nothing restarted')
    sys.exit(1)

compile_err = sh('cd %s && %s -m py_compile appn.py models.py'
                 % (APP, sys.executable))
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


print('stopping pid %d' % PID)
stop(PID)
NEWPID = launch()
code, data, body = wait_healthy()

if code != '200' or not isinstance(data, dict):
    print('MARKET CHECK FAILED code=%s body=%s' % (code, body[:300]))
    restore_code()
    stop(NEWPID)
    NEWPID = launch()
    code2, data2, _ = wait_healthy(60)
    print('after rollback: code=%s total=%s' % (code2, (data2 or {}).get('total')))
    print('ROLLED BACK appn.py and models.py and relaunched. The database unpublish is kept;')
    print('the ROLLBACK line above restores it too.')
    sys.exit(1)

print('market total=%s' % data.get('total'))
print('ORDER (id,level,price) %s' % [(p.get('id'), p.get('match_level'), p.get('price'))
                                     for p in data.get('products', [])])
print('DONE')
