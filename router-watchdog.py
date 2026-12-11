#!/usr/bin/env python3
"""مراقب راوتر Flybox: يفحص الإنترنت، ولو قطع يعيد تشغيل الراوتر.
الاستخدام:
  python3 router-watchdog.py probe     # فحص الواجهة وطباعة ما وجده (قراءة فقط)
  python3 router-watchdog.py reboot    # إعادة تشغيل واحدة الآن (اختبار)
  python3 router-watchdog.py run       # حلقة المراقبة المستمرة
بيانات الدخول من /etc/router-watchdog/env بالشكل:
  ROUTER=http://192.168.1.1
  ROUTER_USER=admin
  ROUTER_PASS=xxxx
"""
import base64, json, os, re, sys, time, urllib.parse, urllib.request, urllib.error

ENVF = '/etc/router-watchdog/env'
# فحص ثلاث وجهات مستقلة: نعتبر الشبكة قاطعة فقط لو كلها فشلت في نفس الدورة
CHECK_URLS = [
    'https://api.altaharer.tech/api/v1/health',
    'https://www.google.com/generate_204',
    'https://1.1.1.1/',
]
LOG = '/var/log/router-watchdog.log'
FAILS_TO_REBOOT = 4
COOLDOWN_S = 15 * 60
MAX_PER_HOUR = 3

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

class Client:
    def __init__(self, base):
        self.base = base.rstrip('/')
        self.op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor())
        self.op.addheaders = [('User-Agent', 'Mozilla/5.0')]
    def req(self, path, data=None, json_body=None, timeout=8):
        url = path if path.startswith('http') else self.base + path
        body = None
        headers = {}
        if json_body is not None:
            body = json.dumps(json_body).encode()
            headers['Content-Type'] = 'application/json'
        elif data is not None:
            body = urllib.parse.urlencode(data).encode()
            headers['Content-Type'] = 'application/x-www-form-urlencoded'
        r = urllib.request.Request(url, data=body, headers=headers)
        try:
            with self.op.open(r, timeout=timeout) as resp:
                return resp.status, resp.geturl(), resp.read().decode('utf-8', 'replace')
        except urllib.error.HTTPError as e:
            return e.code, url, e.read().decode('utf-8', 'replace')
        except Exception as e:
            return 0, url, 'ERR %s' % e

def find_form(html):
    forms = []
    for m in re.finditer(r'<form[^>]*>.*?</form>', html, re.I | re.S):
        block = m.group(0)
        action = (re.search(r'action=["\']([^"\']*)', block, re.I) or [None, ''])[1]
        fields = re.findall(r'<input[^>]*name=["\']([^"\']+)["\'][^>]*>', block, re.I)
        pwd = re.search(r'<input[^>]*type=["\']password["\'][^>]*name=["\']([^"\']+)', block, re.I)
        forms.append({'action': action, 'fields': fields,
                      'password_field': pwd.group(1) if pwd else None})
    return forms

REBOOT_WORDS = r'(?i)reboot|restart|reset|power|إعادة|اعاده|تشغيل|ايقاف|إيقاف|ريبوت'

def candidates(html, base):
    out = []
    for m in re.finditer(r'<(a|button|input)\b[^>]*>', html, re.I):
        tag = m.group(0)
        if re.search(REBOOT_WORDS, tag):
            u = re.search(r'(?:href|action|onclick|name|id|value)=["\']([^"\']+)["\']', tag, re.I)
            if u:
                out.append(u.group(1))
    for m in re.finditer(r'<(?:a|button)\b([^>]*)>([^<]{2,40})</(?:a|button)>', html, re.I | re.S):
        if re.search(REBOOT_WORDS, m.group(2)):
            u = re.search(r'href=["\']([^"\']+)["\']', m.group(1), re.I)
            if u:
                out.append(u.group(1))
    for m in re.finditer(r'''(?:href|action|src|onclick)=["']([^"']*)["']''', html, re.I):
        u = m.group(1)
        if re.search(r'(?i)reboot|restart|reset|إعادة|اعاده', u):
            out.append(u)
    out += ['/html/reboot.html', '/reboot', '/goform/reboot', '/api/device/reboot',
            '/cgi-bin/reboot.cgi', '/userRpm/SysRebootRpm.htm']
    seen, uniq = set(), []
    for u in out:
        if u and u not in seen:
            seen.add(u); uniq.append(u)
    return uniq

def login(c, user, pwd, verbose=False):
    st, url, html = c.req('/')
    forms = find_form(html)
    if verbose:
        print('GET / ->', st, url, len(html))
        t = re.search(r'<title[^>]*>(.*?)</title>', html, re.I | re.S)
        print('title:', (t.group(1).strip() if t else '-'))
        print('forms:', forms)
    # 1) نموذج HTML عادي
    for f in forms:
        if not f['password_field']:
            continue
        action = f['action'] or url
        data = {}
        for fld in f['fields']:
            low = fld.lower()
            if low == f['password_field'].lower():
                data[fld] = pwd
            elif re.search(r'user|name|login|account', low):
                data[fld] = user
            else:
                data[fld] = ''
        st2, url2, html2 = c.req(action, data=data)
        if verbose:
            print('POST', action, '->', st2, url2)
        if st2 in (200, 302) and not re.search(r'(?i)invalid|incorrect|خطأ', html2):
            return html2
    # 2) Huawei / Flybox JSON API
    for path, body in [('/api/user/login', {'username': user, 'password': pwd}),
                       ('/api/user/login', {'user': user, 'pass': pwd})]:
        st3, _, html3 = c.req(path, json_body=body)
        if verbose:
            print('JSON', path, '->', st3, html3[:120])
        if st3 == 200 and '"error"' not in html3.lower():
            _, _, home = c.req('/')
            return home
    # 3) Huawei login.cgi (base64)
    st4, _, html4 = c.req('/html/login.cgi', data={
        'Username': base64.b64encode(user.encode()).decode(),
        'Password': base64.b64encode(pwd.encode()).decode(),
        'Language': 'english'})
    if verbose:
        print('login.cgi ->', st4)
    if st4 in (200, 302):
        _, _, home = c.req('/')
        return home
    return None

def reboot(c, user, pwd, verbose=False):
    home = login(c, user, pwd, verbose)
    if home is None:
        log('login failed')
        return False
    for u in candidates(home, c.base):
        for method in ('GET', 'POST'):
            st, url, body = c.req(u, data={} if method == 'POST' else None)
            if verbose:
                print(method, u, '->', st)
            if st in (200, 302) and not re.search(r'(?i)error|denied', body[:400]):
                log('reboot request accepted: %s %s (%s)' % (method, u, st))
                return True
    return False

USAGE_PATHS = ['/api/monitor/status', '/api/device/information', '/api/monitor/monthly',
               '/api/statistic/monthly', '/html/statistic.html', '/html/usage.html',
               '/html/traffic.html', '/api/user/status']
KEYS = ['TotalUsage', 'CurrentMonthDownload', 'CurrentMonthUpload', 'MonthUsage',
        'UsedTraffic', 'TotalTraffic', 'RemainingTraffic', 'CurrentDayUsed']

def usage(c, save=True, verbose=False):
    """بيقرأ صفحة استهلاك البيانات ويطلع الأرقام اللي فيها."""
    found = {}
    for path in USAGE_PATHS:
        st, url, body = c.req(path)
        if verbose:
            print('USAGE', path, '->', st, len(body))
        if st == 200 and len(body) > 20:
            found[path] = body
            if save:
                try:
                    open('/tmp/router-usage.html', 'w').write(body)
                except Exception:
                    pass
    summary = {}
    for body in found.values():
        for k in KEYS:
            m = re.search(r'"?' + k + r'"?\s*[:=]\s*"?([0-9.]+)', body)
            if m:
                summary[k] = m.group(1)
    return {'paths': list(found), 'values': summary}

def write_status(state):
    """يكتب ملف حالة JSON يقرأه أي حد عبر https (المسار من STATUS_FILE في env)."""
    path = env().get('STATUS_FILE', '')
    if not path:
        return
    try:
        tmp = path + '.tmp'
        with open(tmp, 'w') as f:
            json.dump(state, f, ensure_ascii=False)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except Exception as e:
        log('status write failed: %s' % e)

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

def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else 'probe'
    e = env()
    c = Client(e['ROUTER'])
    if mode == 'probe':
        login(c, e.get('ROUTER_USER', ''), e.get('ROUTER_PASS', ''), verbose=True)
        st, url, html = c.req('/')
        print('after-login page:', st, url, len(html))
        print('reboot candidates:', candidates(html, c.base)[:12])
        try:
            open('/tmp/router-page.html', 'w').write(html)
            print('saved: /tmp/router-page.html')
        except Exception:
            pass
        return
    if mode == 'usage':
        login(c, e.get('ROUTER_USER', ''), e.get('ROUTER_PASS', ''), verbose=True)
        u = usage(c, verbose=True)
        log('usage: %s' % json.dumps(u, ensure_ascii=False))
        write_status({'updated': time.strftime('%Y-%m-%d %H:%M:%S'),
                      'internet': internet_ok(), 'usage': u})
        print(json.dumps(u, ensure_ascii=False, indent=2))
        return
    if mode == 'reboot':
        ok = reboot(c, e.get('ROUTER_USER', ''), e.get('ROUTER_PASS', ''), verbose=True)
        log('manual reboot: %s' % ok)
        return
    # run
    fails, last_reboot, reboots = 0, 0, []
    up = True
    last_usage = 0
    last_usage_data = {}
    while True:
        ok = internet_ok()
        if ok:
            if not up:
                log('internet restored')
            up, fails = True, 0
        else:
            fails += 1
            if up:
                log('internet check failed (%d)' % fails)
            up = False
            now = time.time()
            reboots = [t for t in reboots if now - t < 3600]
            if fails >= FAILS_TO_REBOOT and now - last_reboot > COOLDOWN_S and len(reboots) < MAX_PER_HOUR:
                log('rebooting router after %d failures' % fails)
                last_reboot = now
                reboots.append(now)
                if reboot(c, e.get('ROUTER_USER', ''), e.get('ROUTER_PASS', '')):
                    time.sleep(100)
                fails = 0
        now = time.time()
        if now - last_usage > 3600:
            try:
                login(c, e.get('ROUTER_USER', ''), e.get('ROUTER_PASS', ''))
                last_usage_data = usage(c)
                log('usage: %s' % json.dumps(last_usage_data, ensure_ascii=False))
            except Exception as ex:
                log('usage error: %s' % ex)
            last_usage = now
        write_status({
            'updated': time.strftime('%Y-%m-%d %H:%M:%S'),
            'internet': up,
            'consecutive_failures': fails,
            'last_reboot': time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(last_reboot)) if last_reboot else None,
            'reboots_last_hour': len([t for t in reboots if time.time() - t < 3600]),
            'usage': last_usage_data,
        })
        time.sleep(60)

if __name__ == '__main__':
    main()
