from playwright.sync_api import sync_playwright
from pathlib import Path
import subprocess, time
root=str(Path(__file__).resolve().parent.parent/'website')
server=subprocess.Popen(['python','-m','http.server','8765','--bind','127.0.0.1','--directory',root],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
mock=r'''window.supabase={createClient(){let history=[],calls=[];window.testCalls=calls;return {auth:{getSession:async()=>({data:{session:{user:{id:'test-user'}}}}),signOut:async()=>({})},rpc:async(n,a)=>{if(n==='waiter_access')return {data:true};if(n==='waiter_tables')return {data:[{id:'t1',number:12,status:'free',locked:false},{id:'t2',number:23,status:'open',locked:false}]};if(n==='waiter_history')return {data:history};if(n==='waiter_submit'){calls.push(a);const ticket={request_id:a.p_request_id,table_number:12,saved_at:'2026-12-19T07:49:00Z',items:a.p_items.map(x=>({name:'ຕຳໝາກຫຸ່ງ',quantity:x.quantity}))};if(!history.length)history.push(ticket);if(calls.length===1)return {error:{message:'Network timeout'}};return {data:history[0]}};return {error:{message:'Unknown'}}},from(t){let q={select(){return q},eq(){return q},order(){return q},range:async()=>({data:t==='categories'?[{id:'c1',name_lo:'ຕຳ'}]:[{id:'m1',category_id:'c1',name_lo:'ຕຳໝາກຫຸ່ງ'}]})};return q}}}};'''
try:
 with sync_playwright() as p:
  browser=p.chromium.launch(executable_path='/usr/bin/chromium',args=['--no-sandbox'])
  page=browser.new_page(viewport={'width':390,'height':844},is_mobile=True,has_touch=True)
  errors=[];page.on('pageerror',lambda e:errors.append(str(e)));page.on('dialog',lambda d:d.accept())
  page.route('https://cdn.jsdelivr.net/**',lambda r:r.fulfill(status=200,content_type='application/javascript',body=mock))
  
  def local(route):
   name=route.request.url.split('waiter.test/',1)[1].split('?',1)[0] or 'index.html'
   path=Path(root)/name
   if path.is_file(): route.fulfill(path=str(path))
   else: route.fulfill(status=404,body='')
  page.route('https://waiter.test/**',local)
  html=Path(root+'/index.html').read_text().split('<script src=')[0]+'</body></html>'
  page.set_content(html)
  page.add_style_tag(content=Path(root+'/waiter.css').read_text())
  page.evaluate('''()=>{const store=new Map();Object.defineProperty(window,'localStorage',{value:{getItem:k=>store.get(k)??null,setItem:(k,v)=>store.set(k,v),removeItem:k=>store.delete(k)}});if(!crypto.randomUUID)Object.defineProperty(crypto,'randomUUID',{value:()=> 'mock-uuid-'+Math.random()});}''')
  page.add_script_tag(content=mock)
  page.add_script_tag(content=Path(root+'/config.js').read_text())
  page.add_script_tag(content=Path(root+'/waiter.js').read_text())
  page.locator('.hut').first.click();page.locator('.food').first.click();page.locator('.food').first.click();assert page.locator('#cartCount').inner_text()=='2'
  page.locator('#cartBar').click();page.locator('#save').click();page.wait_for_function("document.querySelector('#save').textContent.includes('ລອງ')")
  assert page.locator('.quantity button').first.is_disabled();assert 'Network timeout' in page.locator('#cartNotice').inner_text()
  page.locator('#save').click();page.locator('#ticketDialog').wait_for(state='visible');assert page.locator('#ticketTable').inner_text()=='ຕູບ 12';assert '× 2' in page.locator('#ticketItems').inner_text()
  assert page.evaluate('testCalls[0].p_request_id===testCalls[1].p_request_id');assert page.evaluate("localStorage.getItem('tpg-waiter-pending-v1-test-user')===null")
  page.emulate_media(media='print');assert page.locator('header').is_hidden();assert page.locator('#ticket').is_visible();assert page.locator('#print').is_hidden();page.emulate_media(media='screen')
  page.locator('#closeTicket').click();page.locator('#tabHistory').click();page.locator('.historyRow').wait_for();page.locator('.historyRow button').click();assert page.locator('#ticketTable').inner_text()=='ຕູບ 12';assert not errors,errors
  print('PASS: mobile, cart quantity, unknown-result retry same ID, kitchen ticket, print CSS, history reprint; no JS errors')
  browser.close()
finally: server.terminate()
