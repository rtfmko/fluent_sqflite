# Mutation check of the test suite (an audit tool, not part of CI).
#
# One text mutation at a time (==/!=, <, <=, &&/||, removed await, isEmpty/isNotEmpty, return true/false, +1, continue/break, `!`)
# is applied to a file of the MIRROR (.mirrors/mut, never the working tree), the whole suite runs there, and the failing tests
# are recorded (a mutant no test kills is a missing test or an equivalent mutant; a test that kills nothing is a candidate to
# merge). The mirror file is restored from the checkout after every run.
#
#   bash tool/mirror_test.sh mut test/utils/fluent_retry_test.dart      # makes / syncs the mirror
#   python tool/mutation_check.py plan crud 8 1 lib/src/.../fluent_crud_helper.dart ...   # <module> <count> <seed> <files>
#   python tool/mutation_check.py run crud                              # ~2 minutes per mutant, 8 for one that does not compile
# Results: .mirrors/mutation_results/<module>_<n>.json (killed tests per mutant). A mutant that does not compile shows loadfail > 0.
# Mutation check on a MIRROR of the checkout (never the working tree): applies one text mutation to a file of the mirror,
# runs the whole test suite there, records which tests fail, restores the file from the checkout.
import os,re,sys,json,random,subprocess,shutil,time
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__))).replace('\\','/')
MIR=ROOT+'/.mirrors/mut'          # the mirror made by `bash tool/mirror_test.sh mut <any test>`
OUT=ROOT+'/.mirrors/mutation_results/'; os.makedirs(OUT,exist_ok=True)
OPS=[(r'(?<![=!<>])==(?!=)','!='),(r'!=(?!=)','=='),(r'(?<=[\w\)\]]) < (?=[\w\(\-])','<=',1),(r'(?<=[\w\)\]]) > (?=[\w\(\-])','>=',1),(r' <= ',' < '),(r' >= ',' > '),(r'&&','||'),(r'\|\|','&&'),
     (r'\bawait ',''),(r'\.isEmpty\b','.isNotEmpty'),(r'\.isNotEmpty\b','.isEmpty'),(r'\breturn true;','return false;'),(r'\breturn false;','return true;'),(r' \+ 1\b',' + 0'),(r' - 1\b',''),(r'\bcontinue;','break;'),(r'(?<![=!<>])!(?=[a-zA-Z_(])','')]
def clean_mirror():
    """Removes the mutation mirror (a copy that `bash tool/mirror_test.sh mut ...` makes again); long paths need robocopy on Windows."""
    if not os.path.isdir(MIR): return
    if os.name=='nt':
        import tempfile
        with tempfile.TemporaryDirectory() as empty:
            subprocess.run(['robocopy',empty,MIR.replace('/','\\'),'/MIR','/NFL','/NDL','/NJH','/NJS','/NP'],capture_output=True)
        try: os.rmdir(MIR)
        except OSError: pass
    else: shutil.rmtree(MIR,ignore_errors=True)
def sites(path):
    src=open(ROOT+'/'+path,encoding='utf8',newline='').read()
    out=[];off=0
    for ln,line in enumerate(src.split('\n')):
        s=line.strip()
        if s.startswith('//') or s.startswith('///') or s.startswith('import') or "'" in s and re.search(r"'[^']*(==|&&|!=)[^']*'",s): off+=len(line)+1;continue
        for oi,op in enumerate(OPS):
            p,r=op[0],op[1]
            if len(op)>2 and re.search(r'[A-Z]\w*<|typedef|extends|\bfinal List|\bfinal Map|\bfinal Set',line): continue
            for m in re.finditer(p,line):
                out.append((ln,off+m.start(),off+m.end(),r,s[:100]))
        off+=len(line)+1
    return src,out
def kill_tree(proc):
    """Kills the test run with all its children (flutter_tester keeps the sqlite3.dll locked on Windows, so later mutants would fail to load and count as killed)."""
    try:
        if os.name=='nt': subprocess.run(['taskkill','/T','/F','/PID',str(proc.pid)],capture_output=True)
        else:
            import signal
            os.killpg(proc.pid,signal.SIGKILL)
    except (ProcessLookupError,OSError): pass
    try: proc.kill()
    except OSError: pass
def run_suite(env):
    """Runs `flutter test` in the mirror (own process group, hard limit 600 s); on a timeout the whole tree is killed and a TIMEOUT marker is appended."""
    kw=dict(start_new_session=True) if os.name!='nt' else dict(creationflags=getattr(subprocess,'CREATE_NEW_PROCESS_GROUP',0))
    proc=subprocess.Popen('fvm flutter test --reporter json',shell=True,cwd=MIR,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True,env=env,encoding='utf8',errors='replace',**kw)
    try:
        outp,_=proc.communicate(timeout=600)
        return outp
    except subprocess.TimeoutExpired:
        kill_tree(proc)
        try: outp,_=proc.communicate(timeout=30)
        except Exception: outp=''
        return (outp or '')+'\n{"type":"TIMEOUT"}'
def run(mid,path,start,end,repl,desc):
    src=open(ROOT+'/'+path,encoding='utf8',newline='').read()
    mut=src[:start]+repl+src[end:]
    target=MIR+'/'+path
    open(target,'w',encoding='utf8',newline='').write(mut)
    env=dict(os.environ,FLUENT_TEST_TMP=MIR+'/build/fluent_test_dbs')
    t=time.time()
    try:
        outp=run_suite(env)
    except Exception as e:   # never lose the restore below
        outp='\n{"type":"TIMEOUT"}'
    finally:
        open(target,'w',encoding='utf8',newline='').write(src)   # restore from the checkout's version
    suites={};tests={};fails=[];total=0;loadfail=0
    for line in outp.splitlines():
        try:e=json.loads(line)
        except: continue
        t_=e.get('type')
        if t_=='suite': suites[e['suite']['id']]=e['suite']['path'].replace('\\','/').split('mut/')[-1]
        elif t_=='testStart': tests[e['test']['id']]=(e['test']['name'],e['test']['suiteID'])
        elif t_=='testDone' and e['testID'] in tests:
            nm,s=tests[e['testID']]
            if nm.startswith('loading'):
                if e['result']!='success': loadfail+=1
                continue
            if '(setUpAll)' in nm or '(tearDownAll)' in nm: 
                if e['result']!='success': fails.append((suites[s],'<setupAll> '+nm))
                continue
            total+=1
            if e['result']!='success' and not e.get('skipped'): fails.append((suites[s],nm))
    rec=dict(id=mid,file=path,line_text=desc,repl=repl,secs=round(time.time()-t),total=total,loadfail=loadfail,timeout='TIMEOUT' in outp,fails=fails)
    json.dump(rec,open(OUT+mid+'.json','w'),indent=1)
    return rec
if __name__=='__main__':
    mode=sys.argv[1]
    if mode=='plan':   # plan <module> <n> <seed> files...
        mod,n,seed=sys.argv[2],int(sys.argv[3]),int(sys.argv[4]); files=sys.argv[5:]
        rnd=random.Random(seed); allsites=[]
        for f in files:
            src,s=sites(f)
            for x in s: allsites.append((f,)+x)
        rnd.shuffle(allsites)
        picked=[];seen=set()
        for x in allsites:
            key=(x[0],x[1])
            if key in seen: continue
            seen.add(key);picked.append(x)
            if len(picked)==n: break
        json.dump([dict(id=f'{mod}_{i}',file=x[0],line=x[1],start=x[2],end=x[3],repl=x[4],desc=x[5]) for i,x in enumerate(picked)],open(OUT+f'plan_{mod}.json','w'),indent=1)
        for i,x in enumerate(picked): print(i,x[0].split('/')[-1],x[1]+1,repr(x[5][:80]),'->',repr(x[4]))
    elif mode=='run':   # the mirror is removed at the end, also on failure; the results in mutation_results stay
        plan=json.load(open(OUT+f'plan_{sys.argv[2]}.json'))
        try:
            for m in plan:
                if os.path.exists(OUT+m['id']+'.json'): continue
                r=run(m['id'],m['file'],m['start'],m['end'],m['repl'],m['desc'])
                print(m['id'],m['file'].split('/')[-1],m['line']+1,'secs',r['secs'],'total',r['total'],'loadfail',r['loadfail'],'killed',len(r['fails']),flush=True)
        finally:
            clean_mirror()
    elif mode=='clean': clean_mirror()
