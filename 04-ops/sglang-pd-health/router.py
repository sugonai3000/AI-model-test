import json,sys,urllib.request as http
class NoRedirect(http.HTTPRedirectHandler):
    def redirect_request(self,*args):
        return None
client=http.build_opener(http.ProxyHandler({}),NoRedirect())
def get(url):
    with client.open(url,timeout=6) as r:
        if r.status!=200:
            raise ValueError()
        return r.read()
def check(router,model,plan):
    if not plan or set(plan.values())!={'prefill','decode'}:
        raise ValueError()
    get(router+'/health')
    ws=json.loads(get(router+'/workers'))['workers']
    if len(ws)!=len(plan) or {w['url']:w['worker_type'] for w in ws}!=plan:
        sys.exit('worker topology mismatch')
    if any(w['is_healthy'] is not True for w in ws):
        sys.exit('unhealthy worker: '+str([u for u in plan if any(w['url']==u and not w['is_healthy'] for w in ws)]))
    for url in plan:
        print('checking',plan[url],url,flush=True)
        get(url.rstrip('/')+'/health')
    if model not in [m['id'] for m in json.loads(get(router+'/v1/models'))['data']]:
        sys.exit('model mismatch')
    print('OK',len(plan))
if __name__=='__main__':
    try:
        with open(sys.argv[3],encoding='utf8') as f:
            check(sys.argv[1].rstrip('/'),sys.argv[2],json.load(f))
    except Exception as e:
        print('unknown',type(e).__name__)
        sys.exit(2)
