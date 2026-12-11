#!/usr/bin/env python3
"""مراقب راوتر Orange Flybox HH40V (TCL): يفحص الإنترنت، ولو قطع يعيد تشغيل الراوتر.
الواجهة اللي بيستخدمها الراوتر هي /jrd/webapi (JSON-RPC) زي واجهة TCL/Alcatel.

الاستخدام:
  router-watchdog.py discover   # يكتشف واجهة الراوتر ويجرب الدخول (قراءة فقط)
  router-watchdog.py probe      # يقرأ حالة الراوتر ويطبعها
  router-watchdog.py usage      # يقرأ استهلاك الداتا
  router-watchdog.py reboot     # إعادة تشغيل واحدة (اختبار)
  router-watchdog.py run        # حلقة المراقبة المستمرة

بيانات الدخول من /etc/router-watchdog/env:
  ROUTER=http://192.168.1.1
  ROUTER_USER=admin
  ROUTER_PASS=xxxx
"""
import base64, json, os, re, sys, time, urllib.parse, urllib.request, urllib.error

ENVF = '/etc/router-watchdog/env'
LOG = '/var/log/router-watchdog.log'
STATE_DIR = '/etc/router-watchdog'

# الشبكة تعتبر قاطعة فقط لو كل الوجهات دي فشلت في نفس الدورة
CHECK_URLS = [
    'https://api.altaharer.tech/api/v1/health',
    'https://www.google.com/generate_204',
    'https://1.1.1.1/',
]
FAILS_TO_REBOOT = 4
COOLDOWN_S = 15 * 60
MAX_PER_HOUR = 3

# مفاتيح واجهة TCL/HH40V (احتياطي لو مقدرناش نقرأها من /dist/build.js)
VKEY_FALLBACK = 'KSDHSDFOGQ5WERYTUIQWERTYUISDFG1HJZXCVCXBN2GDSMNDHKVKFsVBNf'
KEY_FALLBACK = 'e5dl12XYVggihggafXWf0f2YSf2Xngd1'

USAGE_METHODS = ['GetUsageRecord', 'GetUsageSettings', 'GetActiveData',
                 'GetConnectionState', 'GetSystemStatus']
# قراءات للاكتشاف: كلها قراءة فقط، بتورينا أي دالة فيها أي أرقام
READ_METHODS = ['GetSystemStatus', 'GetSystemInfo', 'GetConnectionState', 'GetNetworkInfo',
                'GetUsageRecord', 'GetUsageSettings', 'GetCurrentData', 'GetExtendTimes',
                'GetConnectedDeviceList', 'GetBlockDeviceList', 'GetClientConfiguration',
                'GetLanStatistics', 'GetLanPortInfo', 'GetWlanStatistics', 'GetCurrentTime',
                'GetSimStatus', 'GetLanSettings', 'GetDeviceNewVersion']
EXTRA_METHODS = ['GetSystemInfo', 'GetNetworkInfo', 'GetLanSettings', 'GetLanUserInfo',
                 'GetClientList', 'GetAssociatedDeviceList']

def env():
    d = {'ROUTER': 'http://192.168.1.1'}
    try:
        for line in open(ENVF):
            line = line.strip()
            if '=' in line and not line.startswith('#'):
                k, v = line.split('=', 1)
                d[k.strip()] = v.strip()
    except FileNotFoundError:
        pass
    return d

def log(msg):
    line = '%s %s' % (time.strftime('%Y-%m-%d %H:%M:%S'), msg)
    print(line, flush=True)
    try:
        with open(LOG, 'a') as f:
            f.write(line + '\n')
    except Exception:
        pass

def status_path():
    return env().get('STATUS_FILE', '')

def discover_path():
    p = env().get('DISCOVER_FILE', '')
    if p:
        return p
    st = status_path()
    if st.endswith('.json'):
        return st[:-5] + '-discover.json'
    return ''

def _write_json(path, obj):
    if not path:
        return False
    try:
        tmp = path + '.tmp'
        with open(tmp, 'w') as f:
            json.dump(obj, f, ensure_ascii=False, indent=1)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
        return True
    except Exception as e:
        log('write %s failed: %s' % (path, e))
        return False

def encrypt(s, key):
    """تشفير واجهة TCL: بايت لكل حرف، مفتاح متكرر."""
    out = []
    if not s:
        return ''
    for i, ch in enumerate(s):
        c = ord(ch)
        k = ord(key[i % len(key)])
        out.append(chr((k & 0xF0) | ((c & 0xF) ^ (k & 0xF))))
        out.append(chr((k & 0xF0) | ((c >> 4) ^ (k & 0xF))))
    return ''.join(out)

class Jrd:
    """عميل /jrd/webapi للراوتر. بيحفظ التوكن وبيستخدمه في كل نداء بعده."""

    def __init__(self, base):
        self.base = base.rstrip('/')
        self.vkey = VKEY_FALLBACK
        self.key = KEY_FALLBACK
        self.token = None
        self.user = None
        self.last_raw = ''
        self.keys_from = 'fallback'
        self.op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor())

    def http(self, path, data=None, headers=None, timeout=15):
        url = path if path.startswith('http') else self.base + path
        req = urllib.request.Request(url, data=data, headers=headers or {})
        try:
            with self.op.open(req, timeout=timeout) as r:
                return r.status, r.read().decode('utf-8', 'replace')
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode('utf-8', 'replace')
        except Exception as e:
            return 0, 'ERR %s' % e

    def load_keys(self, verbose=False):
        st, js = self.http('/dist/build.js', timeout=40)
        if st == 200 and len(js) > 200:
            m = re.search(r'_TclRequestVerificationKey\W{0,4}"([^"]{8,200})"', js)
            if m:
                self.vkey = m.group(1)
            m2 = None
            for m2 in re.finditer(r't=["\']([A-Za-z0-9+/=]{8,120})["\']', js):
                pass
            pos = js.find('encrypt')
            if pos > 0:
                near = js[pos:pos + 600]
                m3 = re.search(r't=["\']([A-Za-z0-9+/=]{8,120})["\']', near)
                if m3:
                    self.key = m3.group(1)
            self.keys_from = 'build.js (%d bytes)' % len(js)
        if verbose:
            print('keys from:', self.keys_from, '| vkey:', self.vkey[:12] + '...')
        return st, js

    def call(self, method, params=None, timeout=15):
        body = json.dumps({'id': '12', 'jsonrpc': '2.0', 'method': method,
                           'params': params or {}}).encode()
        h = {'_TclRequestVerificationKey': self.vkey,
             'Referer': self.base + '/index.html',
             'Content-Type': 'application/json'}
        if self.token:
            h['_TclRequestVerificationToken'] = encrypt(self.token, self.key)
        st, raw = self.http('/jrd/webapi', data=body, headers=h, timeout=timeout)
        self.last_raw = raw
        try:
            return st, json.loads(raw)
        except Exception:
            return st, {'_raw': raw[:400]}

    def login(self, user, pwd, verbose=False):
        if self.token:
            return True
        for params in ({'UserName': encrypt(user, self.key), 'Password': encrypt(pwd, self.key)},
                       {'UserName': user, 'Password': pwd}):
            st, r = self.call('Login', params)
            if isinstance(r, dict) and isinstance(r.get('result'), dict) and r['result'].get('token'):
                self.token = str(r['result']['token'])
                self.user = user
                log('login OK as %r (token len %d)' % (user, len(self.token)))
                return True
            if verbose:
                print('Login attempt ->', st, json.dumps(r, ensure_ascii=False)[:200])
        log('login failed for %r' % user)
        return False

    def reboot(self, verbose=False):
        st, r = self.call('SetDeviceReboot', timeout=20)
        ok = isinstance(r, dict) and 'result' in r and not (r.get('error'))
        if verbose:
            print('SetDeviceReboot ->', st, json.dumps(r, ensure_ascii=False)[:300])
        return ok

def internet_ok():
    """True لو أي وجهة من الثلاث ردّت. القطع = فشل كل الوجهات في نفس الدورة."""
    for url in CHECK_URLS:
        try:
            with urllib.request.urlopen(url, timeout=5) as r:
                if r.status < 400:
                    return True
        except Exception:
            continue
    return False

WORKING_USER = {'name': None}

def remember_user(u):
    """يحفظ اسم المستخدم اللي نجح في الإعدادات، عشان المحاولات الجاية تبقى صح."""
    try:
        lines = open(ENVF).read().splitlines()
    except Exception:
        return
    out, done = [], False
    for line in lines:
        if line.startswith('ROUTER_USER='):
            out.append('ROUTER_USER=' + u)
            done = True
        else:
            out.append(line)
    if not done:
        out.append('ROUTER_USER=' + u)
    try:
        tmp = ENVF + '.tmp'
        with open(tmp, 'w') as f:
            f.write('\n'.join(out) + '\n')
        os.chmod(tmp, 0o600)
        os.replace(tmp, ENVF)
        log('saved working router user %r' % u)
    except Exception as ex:
        log('could not save working user: %s' % ex)

def connect(e, verbose=False):
    """يعمل عميل ويسجل دخول. بيجرب المستخدم المحفوظ وبعده admin."""
    j = Jrd(e.get('ROUTER', 'http://192.168.1.1'))
    j.load_keys(verbose)
    pwd = e.get('ROUTER_PASS', '')
    for u in [WORKING_USER['name'], e.get('ROUTER_USER', ''), 'admin']:
        if not u:
            continue
        if j.login(u, pwd, verbose):
            WORKING_USER['name'] = u
            if e.get('ROUTER_USER') != u:
                remember_user(u)
            return j
    return None

def numbers(obj, out, depth=0):
    """يجمع أي قيم أرقام أسماؤها بتشير لاستهلاك أو داتا."""
    if depth > 6:
        return out
    if isinstance(obj, dict):
        for k, v in obj.items():
            if isinstance(v, (int, float)) and re.search(r'(?i)usage|traffic|byte|data|quota|remain|total|month|flow', str(k)):
                out[str(k)] = v
            elif isinstance(v, str) and re.search(r'^\d+(\.\d+)?$', v) and re.search(r'(?i)usage|traffic|byte|data|quota|remain|total|month|flow', str(k)):
                out[str(k)] = v
            else:
                numbers(v, out, depth + 1)
    elif isinstance(obj, list):
        for v in obj[:50]:
            numbers(v, out, depth + 1)
    return out

def read_usage(j, verbose=False):
    """يقرأ استهلاك الداتا من واجهة الراوتر."""
    res = {'methods': {}, 'values': {}}
    for m in USAGE_METHODS:
        st, r = j.call(m)
        res['methods'][m] = {'status': st, 'ok': isinstance(r, dict) and 'result' in r,
                             'result': r.get('result', r.get('error', r))}
        if verbose:
            print(m, '->', st, json.dumps(res['methods'][m]['result'], ensure_ascii=False)[:200])
    res['values'] = numbers(res['methods'], {})
    # إحصائيات الواجهات: بتورينا الداتا اللي عدت على LAN (السيرفر) وعلى الواي فاي
    res['interfaces'] = {}
    for m in ('GetLanStatistics', 'GetWlanStatistics'):
        st2, r2 = j.call(m)
        if isinstance(r2, dict) and 'result' in r2:
            res['interfaces'][m] = r2['result']
        if verbose:
            print(m, '->', st2, json.dumps(res['interfaces'].get(m), ensure_ascii=False)[:200])
    return res

def probe(j, verbose=True):
    """قراءة حالة الراوتر بدون أي تغيير."""
    out = {}
    for m in ['GetSystemStatus', 'GetSystemInfo', 'GetConnectionState'] + EXTRA_METHODS:
        st, r = j.call(m)
        ok = isinstance(r, dict) and 'result' in r
        out[m] = {'status': st, 'ok': ok,
                  'result': r.get('result', r.get('error', r))}
        if verbose:
            print(m, '->', st, json.dumps(out[m]['result'], ensure_ascii=False)[:300])
    return out

def write_status(state):
    """يكتب ملف حالة JSON منشور، ومعاه ملخص الاكتشاف لو موجود."""
    path = status_path()
    if not path:
        return
    dp = discover_path()
    if dp and os.path.exists(dp):
        try:
            d = json.load(open(dp))
            state['discover'] = {
                'when': d.get('when'),
                'keys_from': d.get('keys_from'),
                'login_ok': d.get('login_ok'),
                'login_user': d.get('login_user'),
                'login_response': d.get('login_response'),
                'shell': d.get('shell'),
                'methods_count': len(d.get('methods') or []),
                'methods': (d.get('methods') or [])[:120],
                'usage_methods': d.get('usage_methods'),
                'reads': {k: v.get('result') for k, v in (d.get('reads') or {}).items()
                          if v.get('ok')},
                'keyword_contexts': d.get('keyword_contexts'),
                'reboot_candidates': d.get('reboot_candidates'),
                'endpoints': (d.get('endpoints') or [])[:40],
                'notes': d.get('notes'),
            }
        except Exception as ex:
            state['discover'] = {'error': str(ex)}
    _write_json(path, state)

METHOD_RE = re.compile(r'["\']((?:Get|Set|Delete|get|set)[A-Za-z0-9_]{2,40})["\']')
ENDPOINT_RE = re.compile(r'''["'`]((?:https?://[^"'`\s]*?)?/(?:jrd|api|goform|cgi-bin|asp|reqproc|ws|ajax|cgi)[^"'`\s]{0,90})["'`]''')

def discover(e, verbose=True):
    """اكتشاف واجهة HH40V: يقرأ /index.html و/dist/build.js، يطلع المفاتيح
    وأسماء دوال الـAPI والمسارات، ويجرب الدخول، ويقرأ الاستهلاك والحالة.
    كله قراءة فقط: مفيش إعادة تشغيل."""
    rep = {'when': time.strftime('%Y-%m-%d %H:%M:%S'),
           'router': e.get('ROUTER', 'http://192.168.1.1'),
           'configured_user': e.get('ROUTER_USER', ''),
           'notes': ['read-only discovery: nothing was rebooted'],
           'methods': [], 'endpoints': [], 'login_attempts': []}
    j = Jrd(rep['router'])
    st, html = j.http('/index.html')
    t = re.search(r'<title[^>]*>(.*?)</title>', html, re.I | re.S)
    rep['shell'] = {'status': st, 'bytes': len(html),
                    'title': (t.group(1).strip() if t else ''),
                    'head': html[:600],
                    'script_srcs': re.findall(r'<script[^>]+src=["\']([^"\']+)["\']', html, re.I)[:10]}
    kst, js = j.load_keys(verbose)
    rep['keys_from'] = j.keys_from
    rep['build_js'] = {'status': kst, 'bytes': len(js)}
    if js:
        rep['methods'] = sorted(set(m.group(1) for m in METHOD_RE.finditer(js)))
        eps = {}
        for m in ENDPOINT_RE.finditer(js):
            eps[m.group(1)] = eps.get(m.group(1), 0) + 1
        rep['endpoints'] = [{'path': k, 'count': v} for k, v in
                            sorted(eps.items(), key=lambda x: -x[1])[:60]]
        for kw in ('reboot', 'Reboot', 'restart', 'usage', 'Usage', 'traffic',
                   'UseData', 'HUseData', 'MonthlyPlan', 'ConnectedDeviceList'):
            i = js.find(kw)
            if i > 0:
                rep.setdefault('keyword_contexts', {})[kw] = re.sub(r'\s+', ' ', js[max(0, i - 100):i + 140])
    rep['reboot_candidates'] = [m for m in rep['methods'] if re.search(r'(?i)reboot|restart|poweroff|reset', m)]
    rep['usage_methods'] = [m for m in rep['methods'] if re.search(r'(?i)usage|traffic|data|statis|flow', m)]
    # محاولات دخول: المستخدم المحفوظ ثم admin (بحد أقصى، عشان الحساب ميتقفلش)
    pwd = e.get('ROUTER_PASS', '')
    for u in [x for x in [e.get('ROUTER_USER', ''), 'admin'] if x]:
        jj = Jrd(rep['router'])
        jj.vkey, jj.key, jj.keys_from = j.vkey, j.key, j.keys_from
        st2, r = jj.call('Login', {'UserName': encrypt(u, jj.key), 'Password': encrypt(pwd, jj.key)})
        rep['login_attempts'].append({'user': u, 'status': st2,
                                      'response': json.dumps(r, ensure_ascii=False)[:400]})
        if verbose:
            print('Login', u, '->', st2, json.dumps(r, ensure_ascii=False)[:200])
        if isinstance(r, dict) and isinstance(r.get('result'), dict) and r['result'].get('token'):
            jj.token = str(r['result']['token'])
            rep['login_ok'] = True
            rep['login_user'] = u
            rep['login_response'] = json.dumps(r, ensure_ascii=False)[:400]
            WORKING_USER['name'] = u
            if e.get('ROUTER_USER') != u:
                remember_user(u)
            rep['usage'] = read_usage(jj, verbose)
            rep['reads'] = {}
            for m in READ_METHODS:
                st3, r3 = jj.call(m)
                rep['reads'][m] = {'status': st3,
                                   'ok': isinstance(r3, dict) and 'result' in r3,
                                   'result': r3.get('result', r3.get('error', r3))}
                if verbose:
                    print('READ', m, '->', st3, json.dumps(rep['reads'][m]['result'], ensure_ascii=False)[:160])
            break
    else:
        rep['login_ok'] = False
    # مسارات محتملة كإحتياطي لو الـbuild.js مش موجود
    if not rep['endpoints']:
        rep['endpoints'] = [{'path': p, 'count': 1} for p in
                            ['/jrd/webapi', '/cgi-bin/webproc', '/goform/goform_set_cmd_process']]
    dp = discover_path()
    if _write_json(dp, rep):
        rep['public_url'] = 'https://api.altaharer.tech/uploads/' + os.path.basename(dp)
        if verbose:
            print('discover report:', rep['public_url'])
    write_status({'updated': time.strftime('%Y-%m-%d %H:%M:%S'),
                  'internet': internet_ok(),
                  'login_ok': rep.get('login_ok'),
                  'usage': (rep.get('usage') or {}).get('values', {})})
    if verbose:
        print('login_ok:', rep.get('login_ok'), 'as', rep.get('login_user'))
        print('methods found:', len(rep['methods']))
        print('reboot candidates:', rep['reboot_candidates'][:10])
        print('usage methods:', rep['usage_methods'][:12])
    return rep

def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else 'probe'
    e = env()
    if mode == 'discover':
        discover(e, verbose=True)
        return
    j = connect(e, verbose=(mode in ('probe', 'usage', 'reboot')))
    if mode == 'probe':
        if not j:
            print('login failed')
            return
        probe(j, verbose=True)
        return
    if mode == 'usage':
        if not j:
            print('login failed')
            return
        u = read_usage(j, verbose=True)
        log('usage: %s' % json.dumps(u['values'], ensure_ascii=False))
        write_status({'updated': time.strftime('%Y-%m-%d %H:%M:%S'),
                      'internet': internet_ok(), 'login_ok': True, 'usage': u['values']})
        print(json.dumps(u, ensure_ascii=False, indent=2))
        return
    if mode == 'reboot':
        if not j:
            print('login failed')
            return
        ok = j.reboot(verbose=True)
        log('manual reboot: %s' % ok)
        return
    # run: حلقة المراقبة
    # لو مفيش تقرير اكتشاف، أو التقرير بيقول إن الدخول فشل، نعمله عند بدء الخدمة
    try:
        dp = discover_path()
        need = True
        if dp and os.path.exists(dp):
            need = not (json.load(open(dp)).get('login_ok'))
        if need:
            log('startup discovery')
            discover(e, verbose=True)
    except Exception as ex:
        log('startup discover failed: %s' % ex)
    last_disc_try = 0
    fails, last_reboot, reboots = 0, 0, []
    up = True
    last_usage = 0
    last_usage_data = {}
    usage_prev = None
    usage_delta = None
    usage_at = None
    clients = None
    interfaces = None
    while True:
        ok = internet_ok()
        if ok:
            if not up:
                log('internet restored')
            up, fails = True, 0
        else:
            fails += 1
            if up:
                log('internet check failed (%d/%d)' % (fails, FAILS_TO_REBOOT))
            up = False
            now = time.time()
            reboots = [t for t in reboots if now - t < 3600]
            if fails >= FAILS_TO_REBOOT and now - last_reboot > COOLDOWN_S and len(reboots) < MAX_PER_HOUR:
                j = connect(e)
                if j:
                    log('rebooting router after %d failed checks' % fails)
                    if j.reboot():
                        log('reboot request accepted')
                        last_reboot = now
                        reboots.append(now)
                        time.sleep(120)
                        fails = 0
                    else:
                        log('reboot request rejected')
                else:
                    log('cannot login to reboot')
        now = time.time()
        if now - last_usage > 3600:
            jj = connect(e)
            if jj:
                try:
                    u = read_usage(jj)
                    prev, prev_at = last_usage_data, usage_at
                    last_usage_data = u['values']
                    usage_at = time.strftime('%Y-%m-%d %H:%M:%S')
                    if prev:
                        usage_delta = {k: (u['values'][k] - prev[k]) for k in u['values']
                                       if isinstance(u['values'].get(k), (int, float))
                                       and isinstance(prev.get(k), (int, float))}
                        usage_prev = {'at': prev_at, 'values': prev}
                    log('usage: %s' % json.dumps(last_usage_data, ensure_ascii=False))
                    stc, rc = jj.call('GetConnectedDeviceList')
                    if isinstance(rc, dict) and 'result' in rc:
                        clients = rc['result']
                    interfaces = u.get('interfaces') or {}
                except Exception as ex:
                    log('usage error: %s' % ex)
            last_usage = now
        dp = discover_path()
        if (not dp or not os.path.exists(dp)) and time.time() - last_disc_try > 600:
            last_disc_try = time.time()
            try:
                log('discover report missing, running discovery')
                discover(e, verbose=True)
            except Exception as ex:
                log('loop discover failed: %s' % ex)
        write_status({
            'updated': time.strftime('%Y-%m-%d %H:%M:%S'),
            'internet': up,
            'consecutive_failures': fails,
            'last_reboot': time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(last_reboot)) if last_reboot else None,
            'reboots_last_hour': len([t for t in reboots if time.time() - t < 3600]),
            'usage': last_usage_data,
            'usage_at': usage_at,
            'usage_prev': usage_prev,
            'usage_delta': usage_delta,
            'clients': clients,
            'interfaces': interfaces,
        })
        time.sleep(60)

if __name__ == '__main__':
    main()
