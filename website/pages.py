"""HTML for gbos86.com. Everything user-supplied goes through html.escape (e())."""
import html, os, re, time, urllib.parse
import laptops

e = html.escape


def _ver(f):
    try:
        return str(int(os.path.getmtime(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'static', f))))
    except OSError:
        return '0'


CSS_V, JS_V = _ver('site.css'), _ver('site.js')
URL_RE = re.compile(r'(https?://[^\s<>"\']+)')


def render_body(text):
    """Escape everything, then allow: ``` code ```, `code`, **bold**, '> ' quotes and bare http(s) links."""
    out = []
    for i, part in enumerate(text.split('```')):
        if i % 2 == 1:
            out.append('<pre><code>' + e(part.strip('\n')) + '</code></pre>')
            continue
        lines = []
        for line in part.split('\n'):
            s = e(line)
            s = re.sub(r'`([^`]+)`', r'<code>\1</code>', s)
            s = re.sub(r'\*\*([^*]+)\*\*', r'<strong>\1</strong>', s)
            s = URL_RE.sub(lambda m: '<a href="%s" rel="nofollow ugc noopener" target="_blank">%s</a>' % (m.group(1), m.group(1)), s)
            if s.startswith('&gt; '):
                s = '<span class="q">' + s[5:] + '</span>'
            lines.append(s)
        out.append('<br>'.join(lines))
    return ''.join(out)


def ago(ts):
    d = int(time.time()) - ts
    if d < 60: return 'just now'
    if d < 3600: return '%d min ago' % (d // 60)
    if d < 86400: return '%d h ago' % (d // 3600)
    if d < 86400 * 30: return '%d d ago' % (d // 86400)
    return time.strftime('%d %b %Y', time.gmtime(ts))


def when(ts):
    return time.strftime('%d %b %Y, %H:%M UTC', time.gmtime(ts))


TURNSTILE_SITE = ''


def captcha():
    if not TURNSTILE_SITE:
        return ''
    return ('<div class="cf-turnstile" data-sitekey="%s" data-theme="auto"></div>'
            '<script src="https://challenges.cloudflare.com/turnstile/v0/api.js" async defer></script>' % e(TURNSTILE_SITE))


def csrf(req):
    return '<input type="hidden" name="csrf" value="%s">' % req.csrf


def hp():
    return '<div class="hp" aria-hidden="true"><label>Website <input name="website" tabindex="-1" autocomplete="off"></label></div>'


NAV = [('docs', 'Install &amp; Docs', '/docs'), ('hardware', 'Hardware', '/hardware'), ('download', 'Get it', '/download'),
       ('forum', 'Forum', '/forum'), ('faq', 'FAQ', '/faq'), ('about', 'About', '/about'), ('contact', 'Contact', '/contact')]


def layout(req, title, body, desc='', nav=''):
    full = 'gbOS86' if title.startswith('gbOS86') else title + ' | gbOS86'
    desc = desc or 'gbOS86: GooglebookOS for non-Google PCs. Patched, with hardware detection for Intel and AMD laptops.'
    links = ''.join('<a href="%s"%s>%s</a>' % (u, ' class="on"' if k == nav else '', t) for k, t, u in NAV)
    if req.user:
        acct = ('<a class="user" href="/u/%s">%s</a>%s<form method="post" action="/logout" class="inline">%s<button class="link">Log out</button></form>'
                % (urllib.parse.quote(req.user['name']), e(req.user['name']), '<a href="/admin">Admin</a>' if req.user['is_admin'] else '', csrf(req)))
    else:
        acct = '<a href="/login">Log in</a><a class="btn small" href="/register">Join</a>'
    return '''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>%s</title><meta name="description" content="%s">
<meta property="og:title" content="%s"><meta property="og:description" content="%s"><meta property="og:type" content="website">
<meta property="og:image" content="https://gbos86.com/static/og.png"><meta name="twitter:card" content="summary_large_image">
<meta name="theme-color" content="#0b5fff"><link rel="icon" href="/static/favicon.png"><link rel="apple-touch-icon" href="/static/apple-touch-icon.png">
<link rel="stylesheet" href="/static/site.css?v=%s"></head><body>
<div class="coffee"><a href="https://buymeacoffee.com/vihaannathan" rel="noopener" target="_blank">&#9749; Buy me a coffee</a></div>
<header class="top"><div class="wrap bar">
<a class="brand" href="/"><img src="/static/laptop.png" alt="" width="46" height="25"><span>gb<b>OS</b>86</span></a>
<button class="burger" aria-label="Menu" aria-expanded="false" data-burger>&#9776;</button>
<nav class="main" id="nav">%s</nav>
<div class="acct" id="acct">%s</div></div></header>
<main class="wrap">%s</main>
<footer><div class="wrap foot"><div><strong>gbOS86</strong> GooglebookOS for Non-Google PCs<br>
<span class="mut">Community project. Not affiliated with or endorsed by Google. Android and Chrome are trademarks of Google LLC.</span><br><span class="mut">Free and built in spare time. <a href="https://buymeacoffee.com/vihaannathan" rel="noopener" target="_blank">&#9749; Buy me a coffee</a></span></div>
<div class="flinks"><a href="/docs/install">Install guide</a><a href="/hardware">Hardware</a><a href="/forum">Forum</a><a href="https://discord.gg/h9AD9fSnDT" rel="noopener" target="_blank">Discord</a><a href="https://github.com/linuxkid473/gbos-x86" rel="noopener" target="_blank">GitHub</a><a href="/faq">FAQ</a><a href="/contact">Contact</a></div></div></footer>
<script src="/static/site.js?v=%s" defer></script></body></html>''' % (e(full), e(desc), e(full), e(desc), CSS_V, links, acct, body.replace('<!--CAP-->', captcha()), JS_V)


WELCOME_POST = '''Welcome to the gbOS86 community.

gbOS86 runs Google's Googlebook OS on ordinary Intel and AMD laptops. It boots from a USB stick (live), installs to the internal SSD, or updates an existing install without touching your data.

**What works today:** Intel 4th gen and newer or AMD Ryzen (AVX2 is needed), with Wi-Fi, Bluetooth, sound and touchpad drivers picked at every start. See what people have tried: https://gbos86.com/hardware. Your reports matter.

**How to help**
- Read the install guide: https://gbos86.com/docs/install
- Post your laptop and your `hwdetect.txt` in Hardware Compatibility
- Report bugs in Support with the logs from `gbos/logs/boot-N/`

Be kind, be specific, attach logs.'''


# ------------------------------------------------------------------ home
def home(req, cats, latest, news, st):
    cat_rows = ''.join('<li><a href="/forum/c/%s"><strong>%s</strong><span>%s</span></a><em>%d threads</em></li>' % (c['slug'], e(c['title']), e(c['descr']), c['nt']) for c in cats[1:7])
    lat = ''.join('<li><a href="/forum/t/%d">%s</a><span>%s &middot; %s &middot; %s</span></li>' % (t['id'], e(t['title']), e(t['ctitle']), e(t['author']), ago(t['last_post'])) for t in latest) \
        or '<li class="mut">No threads yet. Be the first.</li>'
    nw = ''.join('<li><a href="/forum/t/%d">%s</a><span>%s</span></li>' % (n['id'], e(n['title']), ago(n['created'])) for n in news)
    page = '''
<section class="hero"><div class="hero-text">
<p class="eyebrow">GooglebookOS for Non-Google PCs</p>
<h1>Run Googlebook OS on the laptop you already own.</h1>
<p class="lead">gbOS86 is a patched, hardware-detecting build of Google's Googlebook OS for Intel and AMD laptops. Make a USB stick with one program, try it live, then install it if you like it.</p>
<div class="cta"><a class="btn" href="/download">Download the USB maker</a><a class="btn ghost" href="/docs/install">Install guide</a><a class="btn ghost" href="/hardware">Is my laptop supported?</a><a class="btn ghost" href="/forum">Community forum</a><a class="btn ghost" href="https://discord.gg/h9AD9fSnDT" rel="noopener" target="_blank">Join Discord</a><a class="btn ghost" href="https://github.com/linuxkid473/gbos-x86" rel="noopener" target="_blank">GitHub</a></div>
<ul class="chips"><li>Windows, Mac and Linux image maker</li><li>Secure Boot and touch menu</li><li>Updates from an app, no stick needed</li><li>Live, install or dual boot</li></ul>
</div><div class="hero-art"><img src="/static/logo.png" alt="gbOS86 logo: a laptop running Googlebook OS" width="420" height="420"></div></section>

<section class="demo card"><div class="demo-text"><p class="eyebrow">Running on a Dell Latitude 5300</p><h2>See it running</h2>
<p>Googlebook OS running on a Dell Latitude 5300 business laptop (Intel i5-8365U): the desktop and taskbar, the Bluetooth and Wi-Fi quick settings, the touchpad and keyboard.</p>
<p class="mut">43 seconds, no sound, filmed on the laptop itself. See the <a href="/hardware#tested">laptops people have tried</a>, and <a href="/hardware">help us find out about yours</a>.</p></div>
<video controls preload="metadata" playsinline poster="/static/demo-poster.jpg" width="320" height="568"><source src="/static/demo.mp4" type="video/mp4">Your browser can't play this video. <a href="/static/demo.mp4">Download it</a>.</video></section>

<section class="card"><h2>New: make the stick with one program</h2>
<p>No Docker, WSL, Python or git. It checks your computer, downloads what it needs, builds the image and writes the stick.</p>
<div class="cta">@DL@</div>
<p class="mut">It is new, so <a href="/forum/c/support">tell us</a> if something goes wrong. <a href="/download">What you need</a>.</p></section>

<section class="grid3">
<div class="card"><h3>Patched for your CPU</h3><p>Google's OS expects instructions older chips lack. gbOS86 emulates them in the kernel and pre-patches the hot libraries, so boot and Play Store installs stay fast.</p></div>
<div class="card"><h3>Generic hardware support</h3><p>Every boot reads your devices and loads the right drivers: Intel, Realtek, MediaTek, Qualcomm and Broadcom Wi-Fi, Bluetooth, HDA and SOF audio, I2C and PS/2 touchpads, laptop hotkeys, backlight.</p></div>
<div class="card"><h3>Safe to try</h3><p>Run it live from USB first. Installing erases the SSD only after you type its serial number on the laptop, and Update keeps your data.</p></div>
</section>

<section class="cols"><div class="card"><h2>Latest activity</h2><ul class="list">%s</ul><p><a href="/forum">Open the forum &rarr;</a></p></div>
<div><div class="card"><h2>News</h2><ul class="list">%s</ul></div>
<div class="card"><h2>Community</h2><div class="stats"><div><b>%d</b><span>members</span></div><div><b>%d</b><span>threads</span></div><div><b>%d</b><span>posts</span></div></div></div></div></section>

<section class="card"><h2>Forums</h2><ul class="catlist">%s</ul></section>

<section class="notice"><strong>Tried so far:</strong> @SUMMARY@. See the <a href="/hardware#tested">full list</a>. Post your laptop in
<a href="/forum/c/hardware">Hardware Compatibility</a> and attach <code>hwdetect.txt</code>.</section>''' % (lat, nw, st['members'], st['threads'], st['posts'], cat_rows)
    return page.replace('@DL@', downloads()).replace('@SUMMARY@', laptops.summary())


# ------------------------------------------------------------------ forum
def crumbs(*items):
    return '<nav class="crumbs">' + ' &rsaquo; '.join('<a href="%s">%s</a>' % (u, e(t)) if u else e(t) for t, u in items) + '</nav>'


def forum_index(req, cats):
    rows = []
    for c in cats:
        last = ''
        if c['lastt']:
            title, tid, ts = c['lastt'].split('\x01')
            last = '<a href="/forum/t/%s">%s</a><br><span class="mut">%s</span>' % (tid, e(title[:50]), ago(int(ts)))
        rows.append('<tr><td><a class="ct" href="/forum/c/%s">%s</a><div class="mut">%s</div></td><td class="num">%d</td><td class="num">%d</td><td class="lastc">%s</td></tr>'
                    % (c['slug'], e(c['title']), e(c['descr']), c['nt'], c['np'], last or '<span class="mut">no posts</span>'))
    return ('<div class="pagehead"><h1>Forum</h1><form class="search" action="/search"><input name="q" placeholder="Search threads" aria-label="Search"><button class="btn small">Search</button></form></div>'
            '<div class="card flush"><table class="forum"><thead><tr><th>Forum</th><th class="num">Threads</th><th class="num">Posts</th><th>Last post</th></tr></thead><tbody>%s</tbody></table></div>' % ''.join(rows))


def pager(base, pg, pages_):
    if pages_ <= 1: return ''
    sep = '&' if '?' in base else '?'
    return '<div class="pager">' + ''.join('<a href="%s%sp=%d"%s>%d</a>' % (base, sep, i, ' class="on"' if i == pg else '', i) for i in range(1, pages_ + 1)) + '</div>'


def category(req, cat, ths, pg, pages_):
    rows = ''.join('<tr><td>%s<a class="ct" href="/forum/t/%d">%s</a><div class="mut">by <a href="/u/%s">%s</a> &middot; %s</div></td><td class="num">%d</td><td class="num">%d</td><td class="lastc">%s<br><span class="mut">%s</span></td></tr>'
                   % ('<span class="tag">Pinned</span> ' if t['pinned'] else '', t['id'], e(t['title']), urllib.parse.quote(t['author']), e(t['author']), ago(t['created']),
                      t['replies'], t['views'], e(t['lastby'] or ''), ago(t['last_post'])) for t in ths) or '<tr><td colspan="4" class="mut">No threads yet.</td></tr>'
    can = req.user and (not cat['staff_only'] or req.user['is_admin'])
    btn = '<a class="btn" href="/forum/c/%s/new">New thread</a>' % cat['slug'] if can else ('<a class="btn" href="/login?next=/forum/c/%s/new">Log in to post</a>' % cat['slug'] if not req.user and not cat['staff_only'] else '')
    return (crumbs(('Forum', '/forum'), (cat['title'], None)) + '<div class="pagehead"><div><h1>%s</h1><p class="mut">%s</p></div>%s</div>' % (e(cat['title']), e(cat['descr']), btn)
            + '<div class="card flush"><table class="forum"><thead><tr><th>Thread</th><th class="num">Replies</th><th class="num">Views</th><th>Last</th></tr></thead><tbody>%s</tbody></table></div>' % rows
            + pager('/forum/c/' + cat['slug'], pg, pages_))


def thread(req, t, ps, pg, pages_):
    adm = req.user and req.user['is_admin']
    first_id = ps[0]['id'] if ps else 0
    out = []
    for p in ps:
        tools = ''
        if adm and p['id'] != first_id:
            tools = '<form method="post" action="/forum/mod/delpost/%d" class="inline">%s<button class="link danger">Delete</button></form>' % (p['id'], csrf(req))
        out.append('<article class="post" id="p%d"><aside><a class="pn" href="/u/%s">%s</a>%s<span class="mut">%d posts</span>%s</aside><div class="pb"><div class="pm"><a href="#p%d">%s</a>%s</div><div class="txt">%s</div></div></article>'
                   % (p['id'], urllib.parse.quote(p['author']), e(p['author']), '<span class="tag">Staff</span>' if p['admin'] else '', p['pcount'],
                      ('<span class="mut">%s</span>' % e(p['laptop'])) if p['laptop'] else '', p['id'], when(p['created']), tools, render_body(p['body'])))
    modbar = ''
    if adm:
        def b(a, label): return '<form method="post" action="/forum/mod/%s/%d" class="inline">%s<button class="btn small ghost">%s</button></form>' % (a, t['id'], csrf(req), label)
        modbar = '<div class="modbar">%s%s%s</div>' % (b('unpin' if t['pinned'] else 'pin', 'Unpin' if t['pinned'] else 'Pin'), b('unlock' if t['locked'] else 'lock', 'Unlock' if t['locked'] else 'Lock'), b('delthread', 'Delete thread'))
    if t['locked'] and not adm:
        reply = '<div class="notice">This thread is locked.</div>'
    elif req.user and req.user['created'] > time.time() - 900 and not req.user['is_admin']:
        reply = '<div class="notice">New accounts can post after 15 minutes. Come back soon, or read the <a href="/docs/install">install guide</a> meanwhile.</div>'
    elif req.user:
        reply = ('<form class="card" method="post" action="/forum/t/%d/reply"><h3>Reply</h3>%s<textarea name="body" rows="7" maxlength="20000" required placeholder="Write your reply. **bold**, `code`, ``` blocks ```, &gt; quote"></textarea><button class="btn">Post reply</button></form>' % (t['id'], csrf(req)))
    else:
        reply = '<div class="notice"><a href="/login?next=/forum/t/%d">Log in</a> or <a href="/register">join</a> to reply.</div>' % t['id']
    return (crumbs(('Forum', '/forum'), (t['ctitle'], '/forum/c/' + t['cslug']), (t['title'], None))
            + '<div class="pagehead"><h1>%s%s</h1>%s</div>' % ('<span class="tag">Locked</span> ' if t['locked'] else '', e(t['title']), modbar)
            + pager('/forum/t/%d' % t['id'], pg, pages_) + ''.join(out) + pager('/forum/t/%d' % t['id'], pg, pages_) + reply)


def new_thread(req, cat, title, body, msg):
    return (crumbs(('Forum', '/forum'), (cat['title'], '/forum/c/' + cat['slug']), ('New thread', None))
            + '<form class="card narrow wide" method="post"><h1>New thread</h1><p class="mut">in %s</p>%s%s<label>Title<input name="title" value="%s" maxlength="120" required></label>'
              '<label>Message<textarea name="body" rows="12" maxlength="20000" required placeholder="For hardware reports: laptop model, CPU, what works, what does not, and paste hwdetect.txt in a ``` block.">%s</textarea></label>'
              '<p class="mut">Formatting: **bold**, `code`, ``` code blocks ```, &gt; quotes. Links are made clickable.</p><button class="btn">Post thread</button></form>'
            % (e(cat['title']), ('<p class="err">%s</p>' % e(msg)) if msg else '', csrf(req), e(title), e(body)))


def register(req, msg, name, email):
    return ('<form class="card narrow" method="post" action="/register"><h1>Join gbOS86</h1>%s%s%s<label>Username<input name="name" value="%s" maxlength="24" required autocomplete="username"></label>'
            '<label>Email <span class="mut">(required, never shown)</span><input name="email" type="email" value="%s" maxlength="120" required autocomplete="email"></label>'
            '<label>Password<input name="password" type="password" minlength="10" required autocomplete="new-password"></label>'
            '<label>Repeat password<input name="password2" type="password" minlength="10" required autocomplete="new-password"></label>'
            '<!--CAP--><button class="btn">Create account</button><p class="mut">Already a member? <a href="/login">Log in</a>. Be kind: see the <a href="/faq#rules">rules</a>.</p></form>'
            % (('<p class="err">%s</p>' % e(msg)) if msg else '', csrf(req), hp(), e(name), e(email)))


def login(req, msg, nxt):
    return ('<form class="card narrow" method="post" action="/login"><h1>Log in</h1>%s%s<input type="hidden" name="next" value="%s">'
            '<label>Username<input name="name" maxlength="24" required autocomplete="username"></label>'
            '<label>Password<input name="password" type="password" required autocomplete="current-password"></label>'
            '<!--CAP--><button class="btn">Log in</button><p class="mut">New here? <a href="/register">Create an account</a>.</p></form>'
            % (('<p class="err">%s</p>' % e(msg)) if msg else '', csrf(req), e(nxt)))


def profile(req, u, ths, cnt):
    rows = ''.join('<li><a href="/forum/t/%d">%s</a><span>%s &middot; %s</span></li>' % (t['id'], e(t['title']), e(t['ctitle']), ago(t['created'])) for t in ths) or '<li class="mut">No threads.</li>'
    edit = '<a class="btn small ghost" href="/settings">Edit profile</a>' if req.user and req.user['id'] == u['id'] else ''
    return ('<div class="card"><div class="pagehead"><h1>%s%s</h1>%s</div><p>%s</p><p class="mut">Member since %s &middot; %d posts%s</p></div><div class="card"><h2>Threads</h2><ul class="list">%s</ul></div>'
            % (e(u['name']), ' <span class="tag">Staff</span>' if u['is_admin'] else '', edit, e(u['bio']) or '<span class="mut">No bio.</span>', time.strftime('%b %Y', time.gmtime(u['created'])), cnt,
               (' &middot; Laptop: ' + e(u['laptop'])) if u['laptop'] else '', rows))


def settings(req, msg):
    return ('<form class="card narrow" method="post" action="/settings"><h1>Profile</h1>%s%s<label>Your laptop <span class="mut">(shown under your posts)</span><input name="laptop" value="%s" maxlength="100" placeholder="Dell Latitude 5300, i5-8365U"></label>'
            '<label>About you<textarea name="bio" rows="4" maxlength="500">%s</textarea></label><button class="btn">Save</button></form>'
            % (('<p class="err">%s</p>' % e(msg)) if msg else '', csrf(req), e(req.user['laptop']), e(req.user['bio'])))


def search(req, q, res):
    rows = ''.join('<li><a href="/forum/t/%d">%s</a><span>%s &middot; %s</span></li>' % (r['id'], e(r['title']), e(r['ctitle']), e(r['author'])) for r in res)
    return ('<div class="pagehead"><h1>Search</h1></div><form class="search big" action="/search"><input name="q" value="%s" placeholder="Search threads and posts" autofocus><button class="btn">Search</button></form>%s'
            % (e(q), ('<div class="card"><ul class="list">%s</ul></div>' % rows) if res else ('<p class="mut">No results for "%s".</p>' % e(q) if q else '')))


def contact(req, f, msg, ok):
    if ok:
        return '<div class="card narrow"><h1>Message sent</h1><p>Thanks. We read every message and will reply by email if needed.</p><p><a href="/">Back to the front page</a></p></div>'
    return ('<form class="card narrow wide" method="post" action="/contact"><h1>Contact</h1><p class="mut">Questions, press, bug reports, hardware you would like supported. For help with a problem, the <a href="/forum/c/support">support forum</a> is faster.</p>%s%s%s'
            '<label>Name<input name="name" value="%s" maxlength="80" required></label><label>Email<input name="email" type="email" value="%s" maxlength="120" required></label>'
            '<label>Subject<input name="subject" value="%s" maxlength="120" required></label><label>Message<textarea name="body" rows="8" maxlength="5000" required>%s</textarea></label>'
            '<!--CAP--><button class="btn">Send message</button></form>'
            % (('<p class="err">%s</p>' % e(msg)) if msg else '', csrf(req), hp(), e(f['name']), e(f['email']), e(f['subject']), e(f['body'])))


def admin(req, msgs, users):
    m = ''.join('<article class="card%s"><div class="pm"><strong>%s</strong> &lt;%s&gt; &middot; %s<form method="post" action="/admin" class="inline">%s<input type="hidden" name="handle" value="%d"><button class="link">%s</button></form></div><h3>%s</h3><div class="txt">%s</div></article>'
                % (' done' if x['handled'] else '', e(x['name']), e(x['email']), when(x['created']), csrf(req), x['id'], 'Mark open' if x['handled'] else 'Mark handled', e(x['subject']), render_body(x['body'])) for x in msgs) or '<p class="mut">No messages.</p>'
    u = ''.join('<li><span>%s%s</span><span>%s</span></li>' % (e(x['name']), ' (staff)' if x['is_admin'] else '', when(x['created'])) for x in users)
    return '<div class="pagehead"><h1>Admin</h1></div><h2>Contact messages</h2>%s<h2>Newest members</h2><div class="card"><ul class="list">%s</ul></div>' % (m, u)


# ------------------------------------------------------------------ content pages
REL = 'https://github.com/linuxkid473/gbos-x86/releases/download/usb-maker/'


def downloads():
    return ''.join('<a class="btn%s" href="%s%s">%s</a>' % (c, REL, f, t) for c, f, t in (
        ('', 'gbos86-builder-windows.zip', 'Windows'), ('', 'gbos86-builder-mac.zip', 'Mac (Apple Silicon)'),
        ('', 'gbos86-builder-mac-intel.zip', 'Mac (Intel)'),
        ('', 'gbos86-builder-linux.tar.gz', 'Linux (x86-64)')))


def guide(req):
    return '''<div class="doc"><h1>Install guide</h1>
<p class="lead">From a blank USB stick to a running Googlebook OS. Read it through once before you start: installing can erase your laptop's drive.</p>
<div class="toc card"><strong>On this page</strong><a href="#need">What you need</a><a href="#flash">1. Make the stick</a><a href="#boot">2. Start from it</a><a href="#live">3. Try it live</a><a href="#install">4. Install</a><a href="#update">5. Update later</a><a href="#trouble">If something is wrong</a></div>

<h2 id="need">What you need</h2>
<ul><li>A laptop with a 64-bit processor that has <strong>AVX2</strong>: Intel Core 4th generation or newer, or AMD Ryzen. Most Celeron, Pentium and Atom chips do not have it. See <a href="/hardware">Hardware</a>.</li>
<li>A <strong>USB stick of 16 GB or more</strong> (it will be erased).</li>
<li>A Windows, Mac or Linux computer with about <strong>25 GB free</strong> to make the stick.</li>
<li>For installing: a backup of anything you care about on the laptop. Live mode needs no disk at all.</li></ul>

<h2 id="flash">1. Make the stick</h2>
<p>Download the USB maker and open it. It builds the image from Google's recovery download (7.7 GB, plus a few hundred MB) and writes it to the stick.</p>
<div class="cta">@DL@</div>
<p><a href="/download">If your computer will not open it</a>, or if you prefer the command line.</p>

<h2 id="boot">2. Start from it</h2>
<ol><li>Plug the stick into the laptop and power on.</li><li>Press the boot-menu key (often F12, F9 or Esc) and choose the USB stick (UEFI).</li>
<li>Either turn <strong>Secure Boot off</strong> in the firmware settings (simplest), or leave it on and <a href="/docs/secure-boot">approve the gbOS86 key once</a>.</li></ol>
<p>The gbOS86 menu appears with a countdown. Tap a button, or use the keyboard.</p>
<table class="plain"><tr><td><b>1</b></td><td>Live from USB.</td></tr><tr><td><b>2</b></td><td>Install or update on the internal disk.</td></tr><tr><td><b>3</b></td><td>Boot the installed system (shown when one exists).</td></tr></table>

<h2 id="live">3. Try it live</h2>
<p>Choose <b>1</b>. The first start takes a while. Check that your Wi-Fi, Bluetooth, sound and touchpad work; if not, see <a href="#trouble">troubleshooting</a>.</p>

<h2 id="install">4. Install</h2>
<p>Choose <b>2</b>. You can install <strong>next to Windows or Linux</strong> in unallocated free space (24 GB or more), or give gbOS86 the whole disk.</p>
<div class="notice warn"><strong>The whole-disk install erases the drive.</strong> The installer shows the drive's model and serial number, and you have to type that serial number on the laptop before it erases anything. There is no way to skip it.</div>
<ul><li>NVMe, eMMC and SATA disks work. The firmware must show the disk in AHCI mode, not RAID or Intel RST. Windows may not start after that change unless you prepare it first.</li>
<li>Dual boot needs Secure Boot off.</li></ul>

<h2 id="update">5. Update later</h2>
<p>Installed laptops update from the <strong>gbOS86 Updater</strong> app, without the stick. Apps, accounts and files stay. You can also boot a newer stick, choose <b>2</b>, then <b>Update</b>.</p>

<h2 id="trouble">If something is wrong</h2>
<ul><li>Black screen, a stuck blinking cursor or a reboot loop: try another USB port (USB 2.0 is often more reliable), and send the logs below.</li>
<li>Edit <code>gbos/gbos.cfg</code> on the stick from any computer: <code>HWDETECT=0</code> turns off auto-detection; <code>LOAD_I915=0</code> avoids the Intel graphics driver; <code>DENSITY</code> changes the size of everything.</li>
<li>Every start writes logs to <code>gbos/logs/boot-N/</code> on the stick. <code>hwdetect.txt</code> lists your devices. Zip the newest folder and post it in the <a href="/forum/c/support">support forum</a>.</li></ul></div>'''.replace('@DL@', downloads())


def hardware(req):
    return '''<div class="doc"><h1>Hardware</h1>
<p class="lead">gbOS86 runs on <strong>Intel (4th gen and newer) and AMD Ryzen</strong> laptops; it needs AVX2. At every boot it reads your devices and loads matching drivers.</p>
<div class="notice"><strong>So far:</strong> ''' + laptops.summary() + '''. Reports from your laptop make this table real: <a href="/forum/c/hardware">post yours</a>.</div>
<h2 id="tested">Laptops people have tried</h2>
''' + laptops.table_html() + '''
<h2>What the drivers cover</h2>
<table class="spec"><thead><tr><th>Area</th><th>Supported</th></tr></thead><tbody>
<tr><td>CPU</td><td>Intel Core 4th gen and newer, or AMD Ryzen, with AVX2 (check <code>grep avx2 /proc/cpuinfo</code> on any Linux; many Celeron/Pentium/Atom chips lack it and boot stops with a message). Missing instructions (SHA-NI, AVX-VNNI, GFNI, VAES, VPCLMULQDQ, AVX-IFMA) are emulated in the kernel; the hottest code is pre-patched. Faster on newer CPUs that have them natively.</td></tr>
<tr><td>Graphics, display</td><td>Intel i915 from Skylake to Raptor Lake, eDP panels, HDMI/DP. Newer chips use xe, which needs its own firmware (a Framework 13 Pro stayed black without it); see the list above. Colour fixes apply to i915 only. AMD Radeon: supported. The GPU draws the desktop through a project-built RADV Vulkan driver, with software rendering (slow) as the fallback. Video is decoded by the CPU.</td></tr>
<tr><td>Brightness</td><td>Backlight class and ACPI video, plus laptop hotkey drivers (Dell, HP, ThinkPad, IdeaPad, Asus, Acer, Samsung, MSI, Sony, Fujitsu, LG, Intel HID).</td></tr>
<tr><td>Wi-Fi</td><td>Intel 7260/7265, 8265, 9000-series, AX200/201/210/211, BE200 (iwldvm and iwlmvm). Realtek rtw88 and rtw89. MediaTek mt7921/22/25. Qualcomm ath10k and ath11k. Broadcom brcmfmac.</td></tr>
<tr><td>Bluetooth</td><td>USB Bluetooth from Intel, Realtek, MediaTek, Qualcomm and Broadcom, plus Intel PCIe Bluetooth.</td></tr>
<tr><td>Sound</td><td>Legacy HDA with the common codecs (Realtek, Conexant, Cirrus, IDT/SigmaTel, VIA), or SOF for newer machines with digital mics or SoundWire. The kernel picks per machine. SOF is best effort.</td></tr>
<tr><td>Touchpad, keyboard</td><td>Intel LPSS I2C-HID touchpads (most modern laptops), Intel sensor hub, PS/2 (Synaptics, ALPS, Elan), Synaptics RMI4.</td></tr>
<tr><td>Storage</td><td><strong>Installing works to an internal NVMe, eMMC or SATA disk</strong> (M.2 SATA or 2.5"; a SATA disk is the target when the laptop has no NVMe or eMMC). The BIOS must show the disk in AHCI mode, not RAID or Intel RST. A USB stick and card readers are never a target. SD card readers (Realtek, SDHCI) are supported.</td></tr>
<tr><td>Other</td><td>USB webcams (UVC), Ethernet (r8169, e1000e, igc, common USB adapters).</td></tr></tbody></table>
<h2>Not supported</h2>
<p>Most fingerprint readers, some built-in cameras, NVIDIA graphics and ARM. Suspend works on some laptops only. Some security-chip features (Google GSC, Trusty) do not exist on other laptops, so they are replaced in software.</p>
<h2>The ideal laptop</h2>
<p>A 2018 to 2022 business laptop: <strong>Intel 8th to 11th gen, Intel UHD or Iris Xe graphics, 8 GB or more of RAM, NVMe SSD, 1080p panel, Intel Wi-Fi and Bluetooth, Intel HDA audio</strong>. Dell Latitude, Lenovo ThinkPad and HP EliteBook of that period are the most predictable.</p>
<h2>Reporting your laptop</h2>
<p>Boot the stick once, shut down, put it in another computer and open <code>gbos/logs/boot-N/hwdetect.txt</code>. Post it in <a href="/forum/c/hardware">Hardware Compatibility</a> with the model name and what works.</p></div>'''


def download(req):
    return '''<div class="doc"><h1>Get gbOS86</h1>
<p class="lead">One program that checks your computer, builds the image and writes it to a USB stick. No Docker, WSL, Python or git.</p>
<div class="cta">@DL@</div>
<div class="notice">It is new. If something goes wrong, <a href="/forum/c/support">tell us</a>, or use the command line below.</div>
<h2>Before you start</h2>
<ul><li>About 25 GB of free disk space.</li><li>A USB stick of 16 GB or more. Everything on it will be erased.</li><li>Time to download 7.7 GB from Google, plus a few hundred MB.</li></ul>
<h2>If your computer will not open it</h2>
<p>The program is not signed with a paid developer certificate, so your system asks first.</p>
<ul><li><strong>Mac:</strong> open it once, then System Settings, Privacy &amp; Security, <b>Open Anyway</b>.</li>
<li><strong>Windows:</strong> on the SmartScreen box, <b>More info</b>, then <b>Run anyway</b>.</li>
<li><strong>Linux:</strong> <code>tar -xzf gbos86-builder-linux.tar.gz &amp;&amp; ./gbos86-builder</code></li></ul>
<h2>Why there is no ready-made image</h2>
<p>The image contains Google's OS, which is not ours to hand out. The program downloads it from Google and builds the image on your computer.</p>
<h2>Command line instead</h2>
<p>On macOS or Linux, with Docker and Python 3:</p>
<pre><code>git clone https://github.com/linuxkid473/gbos-x86 &amp;&amp; cd gbos-x86
./build.sh</code></pre>
<p>Source, kernel patches and notes: <a href="https://github.com/linuxkid473/gbos-x86" rel="noopener" target="_blank">GitHub</a>. Next: the <a href="/docs/install">install guide</a>.</p></div>'''.replace('@DL@', downloads())


def faq(req):
    qa = [('Is this official?', 'No. gbOS86 is an independent community project and is not affiliated with or endorsed by Google.'),
          ('Will it work on my laptop?', 'It needs AVX2: Intel Core 4th generation or newer, or AMD Ryzen. Most such laptops start; sound, camera or Wi-Fi may be missing on some. See the <a href="/hardware#tested">tested list</a> and try live mode first.'),
          ('Can I break my laptop?', 'Live mode does not write to the internal drive. A whole-disk install erases it, and only after you type its serial number on the laptop. Dual boot writes only into free space. Back up first.'),
          ('Why is the first boot slow?', 'Google\'s OS uses CPU instructions older chips lack. The kernel emulates them, which costs time. gbOS86 patches the worst offenders and loads those patches before they can slow boot.'),
          ('Does Wi-Fi / Bluetooth / sound work?', 'On most laptops, but not all. See the <a href="/hardware#tested">tested list</a> and send us your <code>hwdetect.txt</code>.'),
          ('How can I support gbOS86?', 'Thanks for asking. The project is free and built in spare time. The most useful help is posting your laptop on the <a href="/hardware">Hardware</a> page and in the forum. If you want to chip in, you can <a href="https://buymeacoffee.com/vihaannathan" rel="noopener" target="_blank">buy me a coffee</a>.'),
          ('Does suspend work?', 'On some laptops. It is not dependable everywhere yet.'),
          ('Why can I not download the image?', 'It contains Google\'s OS. The <a href="/download">USB maker</a> builds it on your computer from Google\'s own download.'),
          ('Can I leave Secure Boot on?', 'Yes, by approving the gbOS86 key once. Dual-boot installs still need it off. It has only been tested in a virtual machine. See <a href="/docs/secure-boot">Secure Boot</a>.'),
          ('Does it work on AMD or ARM?', 'AMD Ryzen laptops with integrated graphics are supported; see the <a href="/hardware#tested">tested list</a>. ARM is not supported.'),
          ('How do I update?', 'Installed laptops use the gbOS86 Updater app. You can also boot a newer stick, choose 2, then Update. Your data is kept.'), ('Can I dual boot?', 'Yes, next to Windows or Linux, in at least 24 GB of unallocated space, with Secure Boot off.'), ('Can I install on a SATA SSD?', 'Yes. NVMe, eMMC and SATA disks work. Set the firmware to AHCI mode, not RAID or Intel RST, or the disk is not visible.')]
    return '<div class="doc"><h1>FAQ</h1>' + ''.join('<details class="card"><summary>%s</summary><p>%s</p></details>' % (q, a) for q, a in qa) + '''
<h2 id="rules">Forum rules</h2><ol><li>Be respectful. No harassment or abuse.</li><li>Attach logs and details when asking for help.</li><li>No spam, ads or off-topic promotion.</li><li>Staff may edit or remove posts and ban accounts that break these rules.</li></ol></div>'''


def about(req):
    return '''<div class="doc"><h1>About gbOS86</h1>
<p class="lead">GooglebookOS for Non-Google PCs.</p>
<p>Googlebook OS is Google's laptop operating system, built on Android. It is made for Google's own hardware, with its own security chip, firmware and kernel. gbOS86 makes it start and run on ordinary Intel and AMD laptops by replacing the parts that depend on that hardware.</p>
<h2>How it works</h2>
<ul><li><strong>A different kernel.</strong> Linux 6.18 built for ordinary x86 laptops, with an emulator that handles CPU instructions older chips lack.</li>
<li><strong>Binary patches.</strong> The libraries that execute those instructions most (zlib checksums and SHA-256 in libcrypto) are replaced by versions that do not need them, but only when the original file matches an exact checksum.</li>
<li><strong>Software stand-ins</strong> for Google-only hardware (security chip, Trusty VM): a software Gatekeeper, hidden or replaced services.</li>
<li><strong>Hardware detection.</strong> At boot it reads every device ID, loads the matching driver and firmware, and writes a report.</li></ul>
<h2>Status</h2>
<p>Boots to the desktop with sign-in and the Play Store, installs to the internal disk or next to another system, and updates itself from an app. How well a laptop works depends on its hardware: see the <a href="/hardware#tested">tested list</a>.</p>
<h2>Support the project</h2><p>gbOS86 is free and built in spare time. If it helped you, you can <a href="https://buymeacoffee.com/vihaannathan" rel="noopener" target="_blank">buy me a coffee</a>. Reports from your laptop help just as much.</p>
<h2>Contact</h2><p>Source code: <a href="https://github.com/linuxkid473/gbos-x86" rel="noopener" target="_blank">github.com/linuxkid473/gbos-x86</a>. Questions: the <a href="/forum">forum</a>, <a href="https://discord.gg/h9AD9fSnDT" rel="noopener" target="_blank">Discord</a> or the <a href="/contact">contact form</a>.</p></div>'''


# ------------------------------------------------------------------ docs section
def docs_index(req):
    import docs
    cards = ''.join('<a class="card doccard" href="/docs/%s"><h3>%s</h3><p class="mut">%s</p></a>' % (s, e(t), e(sm)) for s, t, sm, _ in docs.DOCS)
    return ('<div class="pagehead"><div><h1>Install &amp; Docs</h1><p class="lead">Everything about gbOS86: installing it, how it works, and how to fix it when something is wrong.</p></div></div>'
            '<div class="grid3 docgrid">%s</div>' % cards)


def docs_page(req, slug):
    """(title, html) for one docs page, or None."""
    import docs
    for s, t, sm, fn in docs.DOCS:
        if s == slug:
            body = guide(req) if slug == 'install' else '<div class="doc">' + fn() + '</div>'
            side = ''.join('<a href="/docs/%s"%s>%s</a>' % (x, ' class="on"' if x == slug else '', e(xt)) for x, xt, _, _ in docs.DOCS)
            nxt = [i for i, d in enumerate(docs.DOCS) if d[0] == slug][0]
            pager_ = ''
            if nxt + 1 < len(docs.DOCS):
                pager_ = '<div class="docnext"><a href="/docs/%s">Next: %s &rarr;</a></div>' % (docs.DOCS[nxt + 1][0], e(docs.DOCS[nxt + 1][1]))
            return t, ('<div class="docs"><nav class="docnav" aria-label="Docs"><a class="all" href="/docs">All docs</a>%s</nav><div class="doccol">%s%s'
                       '<p class="mut docfoot">Something wrong or missing? <a href="/contact">Tell us</a> or ask in the <a href="/forum">forum</a>.</p></div></div>' % (side, body, pager_))
    return None
