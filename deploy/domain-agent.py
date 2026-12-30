#!/usr/bin/python3 -I
"""Root-only, fixed-purpose ACME worker. No shell, no user-chosen paths/flags.
Never writes node state. Reads a bounded snapshot; certs are root-owned.
"""
import base64, datetime, fcntl, hashlib, json, os, pathlib, re, shutil, stat, subprocess, tempfile, time
from ipaddress import ip_address
ROOT=pathlib.Path('/etc/aegis-node')
DATA=pathlib.Path('/var/lib/aegis-node')
MANAGED=ROOT/'managed-domains'
ACME=pathlib.Path('/etc/aegis-acme')
WORK=pathlib.Path('/var/lib/aegis-acme')
LOG=pathlib.Path('/var/log/aegis-acme')
GROUP='aegis-node'
DOMAIN_LABEL=re.compile(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z')
EMAIL=re.compile(r'[A-Za-z0-9.!#$%&\x27*+/=?^_\x60{|}~-]+@[A-Za-z0-9.-]+\Z')
REQUEST=re.compile(r'[a-f0-9]{32}\Z')
MAX_STATE=32*1024*1024
def valid_name(name):
    if not isinstance(name,str) or not 4<=len(name)<=253 or '.' not in name or not all(DOMAIN_LABEL.fullmatch(l) for l in name.split('.')):return False
    try:ip_address(name);return False
    except ValueError:return True
def valid(d):
    return isinstance(d,dict) and valid_name(d.get('name')) and isinstance(d.get('email'),str) and len(d['email'])<=254 and EMAIL.fullmatch(d['email']) and isinstance(d.get('request'),str) and REQUEST.fullmatch(d['request']) and type(d.get('auto_renew')) is bool
def load_state():
    fd=os.open(DATA/'state.json',os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_CLOEXEC)
    with os.fdopen(fd,'rb') as f:
        st=os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_size>MAX_STATE:raise ValueError('invalid state')
        raw=f.read(MAX_STATE+1)
        if len(raw)>MAX_STATE:raise ValueError('state too large')
    state=json.loads(raw)
    domains=state.get('domains',[])
    if not isinstance(domains,list) or len(domains)>32:raise ValueError('invalid domain list')
    if not all(valid(d) for d in domains) or len({d['name'] for d in domains})!=len(domains):raise ValueError('invalid domain request')
    primary=state.get('primary_domain')
    if primary is not None:
        if not isinstance(primary,dict) or type(primary.get('auto_renew')) is not bool:raise ValueError('invalid primary renewal settings')
        email=primary.get('email','');request=primary.get('request','')
        if not isinstance(email,str) or len(email)>254 or (email and not EMAIL.fullmatch(email)) or not isinstance(request,str) or (request and not REQUEST.fullmatch(request)) or ((primary['auto_renew'] or request) and not email):raise ValueError('invalid primary renewal request')
    return state,domains
def directory(p,mode,group=None):
    p.mkdir(mode=mode,parents=True,exist_ok=True)
    st=p.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid!=0 or st.st_mode&0o022:raise ValueError('unsafe root directory')
    if group:shutil.chown(p,user='root',group=group)
    p.chmod(mode)
def atomic_json(path,obj):
    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False,mode='w') as f:
        tmp=pathlib.Path(f.name);json.dump(obj,f);f.flush();os.fsync(f.fileno())
    try:
        shutil.chown(tmp,user='root',group=GROUP);tmp.chmod(0o640);os.replace(tmp,path)
    finally:tmp.unlink(missing_ok=True)
def run(args,timeout=240):
    return subprocess.run(args,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=timeout,check=False).returncode
def valid_pair(cert,key,host):
    if not cert.is_file() or not key.is_file():return False
    if run(['/usr/bin/openssl','x509','-in',str(cert),'-checkend','0','-noout'],10)!=0:return False
    # OpenSSL checkhost's output is more reliable across versions than its code.
    out=subprocess.check_output(['/usr/bin/openssl','x509','-in',str(cert),'-checkhost',host,'-noout'],timeout=10)
    if b'does match certificate' not in out:return False
    pub=subprocess.check_output(['/usr/bin/openssl','x509','-in',str(cert),'-pubkey','-noout'],timeout=10)
    kp=subprocess.check_output(['/usr/bin/openssl','pkey','-in',str(key),'-pubout'],timeout=10)
    return pub==kp
def install_pair(domain,cert,key):
    directory(domain,0o750,GROUP)
    current=domain/'current'
    if current.is_symlink() and (current/'fullchain.pem').is_file() and (current/'fullchain.pem').read_bytes()==cert.read_bytes() and (current/'privkey.pem').read_bytes()==key.read_bytes():return False
    generation=pathlib.Path(tempfile.mkdtemp(prefix='cert-',dir=domain))
    try:
        directory(generation,0o750,GROUP)
        for src,name in [(cert,'fullchain.pem'),(key,'privkey.pem')]:
            dst=generation/name;shutil.copyfile(src,dst);shutil.chown(dst,user='root',group=GROUP);dst.chmod(0o640)
        temp=domain/'.current-new';temp.unlink(missing_ok=True);temp.symlink_to(generation.name);os.replace(temp,current)
    except Exception:
        shutil.rmtree(generation,ignore_errors=True);raise
    # Prior generations retained until after the node has reopened the files;
    # always retain at least one previous generation for investigation.
    generations=sorted((p for p in domain.glob('cert-*') if p.is_dir() and not p.is_symlink()),key=lambda p:p.stat().st_mtime,reverse=True)
    for p in generations[3:]:
        if p!=generation:shutil.rmtree(p)
    return True
def update_primary(cert,key,host):
    # This worker may only replace the two canonical root-owned Aegis files.
    # No arbitrary paths, shared Certbot lineages, or external panel PEMs.
    cfg=json.loads((ROOT/'node.json').read_text())
    target_cert=ROOT/'fullchain.pem';target_key=ROOT/'privkey.pem'
    if cfg.get('certificate')!=str(target_cert) or cfg.get('private_key')!=str(target_key) or cfg.get('public_host','').lower()!=host:raise ValueError('primary certificate uses nonstandard paths')
    for p in (target_cert,target_key):
        st=p.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid!=0 or st.st_mode&0o022:raise ValueError('unsafe primary PEM path')
    if not valid_pair(cert,key,host):raise ValueError('invalid primary certificate pair')
    if target_cert.read_bytes()==cert.read_bytes() and target_key.read_bytes()==key.read_bytes():return
    ctl='/usr/bin/systemctl';binary='/usr/local/bin/aegis-node'
    was_active=run([ctl,'is-active','--quiet','aegis-node.service'],15)==0
    with tempfile.TemporaryDirectory(prefix='.primary-renew-',dir=ROOT) as td:
        tmp=pathlib.Path(td)
        for src,name in ((target_cert,'old-cert'),(target_key,'old-key'),(cert,'new-cert'),(key,'new-key')):
            dst=tmp/name;shutil.copyfile(src,dst);shutil.chown(dst,user='root',group=GROUP);dst.chmod(0o640)
        if was_active and run([ctl,'stop','aegis-node.service'],100)!=0:raise ValueError('cannot stop node for TLS update')
        try:
            os.replace(tmp/'new-cert',target_cert);os.replace(tmp/'new-key',target_key)
            if run(['/usr/sbin/runuser','-u',GROUP,'--',binary,'check','-config',str(ROOT/'node.json')],30)!=0:raise ValueError('new certificate validation failed')
            if was_active:
                if run([ctl,'start','aegis-node.service'],100)!=0:raise ValueError('node restart failed')
                for _ in range(20):
                    if run([ctl,'is-active','--quiet','aegis-node.service'],10)==0 and run([binary,'health','-config',str(ROOT/'node.json')],10)==0:
                        if not cfg.get('xray_binary') or not cfg.get('xray_api') or run(['/usr/sbin/runuser','-u',GROUP,'--',cfg['xray_binary'],'api','statsquery','--server='+cfg['xray_api'],'-pattern','user>>>'],10)==0:break
                    time.sleep(1)
                else:raise ValueError('node health check failed after renewal')
        except Exception:
            if was_active:run([ctl,'stop','aegis-node.service'],100)
            os.replace(tmp/'old-cert',target_cert);os.replace(tmp/'old-key',target_key)
            if was_active and run([ctl,'start','aegis-node.service'],100)!=0:raise ValueError('primary certificate rollback restart failed')
            raise
def process(d,in_use,primary=False):
    name=d['name'];path=MANAGED/name;directory(path,0o750,GROUP)
    statuspath=path/'status.json';now=int(time.time())
    status={}
    if statuspath.is_file():
        try:status=json.loads(statuspath.read_text())
        except (ValueError,OSError):pass
    request=d['request'];new=status.get('request')!=request
    # Switching an existing primary to the panel must not issue a duplicate
    # certificate merely because its current, valid certificate came from
    # the standard Certbot lineage. Issue only when due or explicitly asked.
    if primary:
        manual=bool(request) and new
        if not manual and not d['auto_renew']:return False
        if not manual and valid_pair(ROOT/'fullchain.pem',ROOT/'privkey.pem',name) and run(['/usr/bin/openssl','x509','-in',str(ROOT/'fullchain.pem'),'-checkend','2592000','-noout'],10)==0:return False
    live=ACME/'live'/name;cert=live/'fullchain.pem';key=live/'privkey.pem'
    # New request can be retried after an hour; auto-renew check twice daily.
    # Hard minimum interval also applies to repeated user clicks.
    last=int(status.get('attempt',0))
    if last and now-last<3600:return False
    if not new and not d['auto_renew']:return False
    if not new and now-last<43200:return False
    if not new and valid_pair(cert,key,name) and run(['/usr/bin/openssl','x509','-in',str(cert),'-checkend','2592000','-noout'],10)==0:
        try:
            changed=install_pair(path,cert,key)
            if primary:update_primary(cert,key,name)
            atomic_json(statuspath,dict(request=request,status='ready',attempt=now))
            return changed and in_use
        except (OSError,ValueError,subprocess.SubprocessError) as e:
            print('Certificate apply failed:',name,str(e),flush=True)
            atomic_json(statuspath,dict(request=request,status='failed',attempt=now))
            return False
    atomic_json(statuspath,dict(request=request,status='working',attempt=now))
    print('Processing managed certificate:',name,flush=True)
    try:
        command=['/usr/bin/certbot','certonly','--standalone','--non-interactive','--agree-tos','--keep-until-expiring','--config-dir='+str(ACME),'--work-dir='+str(WORK),'--logs-dir='+str(LOG),'--cert-name='+name,'--domains='+name,'--email='+d['email'],'--preferred-challenges=http']
        rc=run(command)
        if rc!=0 or not valid_pair(cert,key,name):raise ValueError('issuance failed; check DNS, TCP 80, ACME limits and /var/log/aegis-acme')
        changed=install_pair(path,cert,key)
        if primary:update_primary(cert,key,name)
        atomic_json(statuspath,dict(request=request,status='ready',attempt=now))
        return changed and in_use
    except (OSError,ValueError,subprocess.SubprocessError) as e:
        print('Certificate operation failed:',name, str(e),flush=True)
        atomic_json(statuspath,dict(request=request,status='failed',attempt=now))
        return False
def main():
    if os.geteuid()!=0:raise SystemExit('root required')
    with open('/run/lock/aegis-installer.lock','a') as lock:
        try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return
        state,domains=load_state()
        if not domains and state.get('primary_domain') is None:return
        for p in (ACME,WORK,LOG):directory(p,0o700)
        directory(MANAGED,0o750,GROUP)
        primary=json.loads((ROOT/'node.json').read_text())['public_host'].lower()
        used={i.get('domain') for i in state.get('inbounds',[]) if isinstance(i,dict)}
        changed=False
        for d in domains:
            if d['name']==primary:continue
            try:changed=process(d,d['name'] in used) or changed
            except (OSError,ValueError,subprocess.SubprocessError) as e:print('Domain worker error:',d['name'],str(e),flush=True)
        primary_settings=state.get('primary_domain')
        if primary_settings is not None and valid_name(primary):
            try:process(dict(name=primary,email=primary_settings.get('email',''),auto_renew=primary_settings['auto_renew'],request=primary_settings.get('request','')),False,True)
            except (OSError,ValueError,subprocess.SubprocessError) as e:
                print('Primary certificate worker error:',str(e),flush=True)
        if changed:
            if run(['/usr/bin/systemctl','try-restart','aegis-node.service'],100)!=0:raise SystemExit('certificates updated; restart failed, review node service')
if __name__=='__main__':main()
