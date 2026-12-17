// Captive-portal pages served to the MikroTik hotspot html-directory.
// MikroTik replaces $(var) placeholders when serving these pages, so the JS below
// deliberately never uses the "$(" character sequence.

export type PortalConfig = { api: string; tenant: string; ispName: string; color: string; support: string };

/** HTML-escape, and neutralise "$" so MikroTik never treats tenant text as a $(variable). */
export const h = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;").replace(/'/g, "&#39;").replace(/\$/g, "&#36;");
/** JSON for embedding inside <script>: no "</script>", no "$(" */
export const js = (v: unknown) => JSON.stringify(v).replace(/</g, "\\u003c").replace(/\$/g, "\\u0024");
const safeColor = (c: string) => (/^#[0-9A-Fa-f]{6}$/.test(c) ? c : "#0E7C66");

const css = (color: string) => `
*{box-sizing:border-box}body{margin:0;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;background:#f4f6f5;color:#13201c}
header{background:${color};color:#fff;padding:18px 16px 26px;text-align:center}
header h1{margin:0;font-size:20px}header p{margin:6px 0 0;opacity:.85;font-size:13px}
main{max-width:460px;margin:-14px auto 24px;padding:0 12px}
.card{background:#fff;border-radius:14px;padding:16px;box-shadow:0 1px 3px rgba(0,0,0,.08);margin-bottom:12px}
.plans{display:grid;grid-template-columns:1fr 1fr;gap:10px}
.plan{border:2px solid #e3e8e6;border-radius:12px;padding:12px;cursor:pointer;text-align:left;background:#fff}
.plan.sel{border-color:${color};background:${color}11}
.plan b{display:block;font-size:15px}.plan .price{font-size:20px;font-weight:700;color:${color};margin:4px 0}
.plan small{color:#5b6b66}
label{font-size:13px;color:#5b6b66;display:block;margin:10px 0 4px}
input{width:100%;padding:12px;border:1px solid #cfd8d5;border-radius:10px;font-size:16px}
button.go{width:100%;margin-top:12px;padding:14px;border:0;border-radius:10px;background:${color};color:#fff;font-size:16px;font-weight:600}
button.go:disabled{opacity:.5}
.msg{padding:10px;border-radius:10px;margin-top:10px;font-size:14px;display:none}
.msg.err{display:block;background:#fdecea;color:#8a1c12}.msg.ok{display:block;background:#e7f6ef;color:#0b5e3f}
.tabs{display:flex;gap:6px;margin-bottom:10px}.tabs button{flex:1;padding:10px 4px;border:0;border-radius:10px;background:#e9eeec;font-weight:600;font-size:13px}
.tabs button.on{background:${color};color:#fff}
footer{text-align:center;font-size:12px;color:#7b8a85;margin:16px}`;

export function loginHtml(c0: PortalConfig): string {
  const c = { ...c0, color: safeColor(c0.color) };
  return `<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${h(c.ispName)} WiFi</title><style>${css(c.color)}</style></head><body>
<header><h1>${h(c.ispName)}</h1><p>Buy a package with M-Pesa and get online instantly</p></header>
<main>
$(if error)<div class="card"><div class="msg err" style="display:block">$(error)</div></div>$(endif)
<div class="card">
  <div class="tabs"><button id="tBuy" class="on" onclick="tab('buy')">Buy</button><button id="tVou" onclick="tab('vou')">Voucher</button><button id="tHome" onclick="tab('home')">Home WiFi</button><button id="tLog" onclick="tab('log')">Login</button></div>
  <div id="buy">
    <div class="plans" id="plans">Loading packages…</div>
    <label>M-Pesa phone number</label><input id="phone" type="tel" inputmode="numeric" placeholder="07XX XXX XXX">
    <button class="go" id="pay" onclick="buy()">Pay with M-Pesa</button>
    <div id="m1" class="msg"></div>
  </div>
  <div id="vou" style="display:none">
    <label>Voucher code</label><input id="code" autocapitalize="characters" placeholder="e.g. 7KQ9ZXMP">
    <button class="go" onclick="voucher()">Connect</button><div id="m2" class="msg"></div>
  </div>
  <div id="home" style="display:none">
    <p style="margin:0 0 8px;font-size:14px">Fast unlimited internet for your home or business, paid monthly by M-Pesa.</p>
    <div class="plans" id="hplans"></div>
    <label>Your name</label><input id="hname" autocomplete="name">
    <label>Phone number</label><input id="hphone" type="tel" inputmode="numeric" placeholder="07XX XXX XXX">
    <label>Location / estate / building</label><input id="hloc">
    <button class="go" id="hreq" onclick="requestInstall()">Request installation</button>
    <div id="m3" class="msg"></div>
    <hr style="border:0;border-top:1px solid #e3e8e6;margin:18px 0 6px">
    <p style="margin:0;font-weight:600">Already connected at home? Pay your bill</p>
    <label>Account number</label><input id="acct" autocapitalize="characters" placeholder="e.g. DN001">
    <label>Phone registered on the account</label><input id="aphone" type="tel" inputmode="numeric" placeholder="07XX XXX XXX">
    <button class="go" id="apay" onclick="payBill()">Pay with M-Pesa</button>
    <div id="m4" class="msg"></div>
  </div>
  <div id="log" style="display:none">
    <label>Username (phone or voucher)</label><input id="u"><label>Password</label><input id="p" type="password">
    <button class="go" onclick="login(document.getElementById('u').value, document.getElementById('p').value)">Login</button>
  </div>
</div>
<footer>Help: ${h(c.support || "contact your provider")} · Powered by SpiritNet</footer>
</main>
<form name="sendin" action="$(link-login-only)" method="post" style="display:none">
  <input type="hidden" name="username"><input type="hidden" name="password">
  <input type="hidden" name="dst" value="$(link-orig)"><input type="hidden" name="popup" value="true">
</form>
<script>
var API=${js(c.api)},TENANT=${js(c.tenant)},MAC="$(mac)",sel=null,CLAIM=null;
function el(i){return document.getElementById(i)}
function esc(t){var d=document.createElement("div");d.textContent=String(t);return d.innerHTML}
function msg(i,t,ok){var m=el(i);m.className="msg "+(ok?"ok":"err");m.textContent=t}
function tab(t){["buy","vou","home","log"].forEach(function(x){el(x).style.display=x==t?"block":"none"});
  el("tBuy").className=t=="buy"?"on":"";el("tVou").className=t=="vou"?"on":"";el("tHome").className=t=="home"?"on":"";el("tLog").className=t=="log"?"on":""}
var hsel=null;
function dur(m){return m%1440==0?(m/1440)+(m==1440?" day":" days"):m%60==0?(m/60)+(m==60?" hour":" hours"):m+" min"}
function login(u,p){var f=document.sendin;f.username.value=u;f.password.value=p;f.submit()}
function req(method,q,body){return fetch(API+(q||""),{method:method,headers:{"Content-Type":"application/json"},body:body?JSON.stringify(body):undefined}).then(function(r){return r.json()})}
req("GET","?action=plans&tenant="+TENANT).then(function(d){
  if(!d.plans){el("plans").textContent=d.error||"Unavailable";return}
  el("plans").innerHTML="";d.plans.forEach(function(p){var b=document.createElement("button");b.className="plan";
    b.innerHTML="<b>"+esc(p.name)+"</b><div class='price'>KES "+Number(p.price).toFixed(0)+"</div><small>"+dur(p.duration_minutes)+" · "+Math.round(p.download_kbps/1024)+" Mbps"+(p.devices>1?" · "+p.devices+" devices":"")+"</small>";
    b.onclick=function(){sel=p.id;Array.prototype.forEach.call(document.querySelectorAll(".plan"),function(x){x.classList.remove("sel")});b.classList.add("sel")};
    el("plans").appendChild(b)});
  var hp=d.home_plans||[];
  if(!hp.length){el("hplans").innerHTML="<small>Ask us about home internet packages.</small>"}
  hp.forEach(function(p){var b=document.createElement("button");b.className="plan";
    b.innerHTML="<b>"+esc(p.name)+"</b><div class='price'>KES "+Number(p.price).toFixed(0)+"</div><small>per month · "+Math.round(p.download_kbps/1024)+" Mbps</small>";
    b.onclick=function(){hsel=p.id;Array.prototype.forEach.call(document.querySelectorAll("#hplans .plan"),function(x){x.classList.remove("sel")});b.classList.add("sel")};
    el("hplans").appendChild(b)})
}).catch(function(){el("plans").textContent="Cannot reach payment server. Check walled garden."});
function poll(id,n){req("POST","",{action:"status",id:id,token:CLAIM}).then(function(s){
  if(s.status=="completed"&&s.username){msg("m1","Paid! Your login: "+s.username+" / "+s.password+" — connecting…",1);setTimeout(function(){login(s.username,s.password)},1500)}
  else if(s.status=="failed"||s.status=="unmatched"){msg("m1",s.reason||"Payment not completed");el("pay").disabled=false}
  else if(n>40){msg("m1","Still waiting… if you paid, use the Login tab with the SMS we sent.");el("pay").disabled=false}
  else setTimeout(function(){poll(id,n+1)},3000)})}
function buy(){if(!sel)return msg("m1","Choose a package");var ph=el("phone").value;if(!ph)return msg("m1","Enter your phone number");
  el("pay").disabled=true;msg("m1","Sending M-Pesa prompt to your phone… enter your PIN",1);
  req("POST","",{action:"buy",tenant:TENANT,plan_id:sel,phone:ph,mac:MAC}).then(function(r){
    if(r.payment_id){CLAIM=r.claim_token;poll(r.payment_id,0)}else{msg("m1",r.error||"Failed");el("pay").disabled=false}})}
function requestInstall(){if(!hsel)return msg("m3","Choose a package");
  var n=el("hname").value,ph=el("hphone").value,l=el("hloc").value;if(!n||!ph||!l)return msg("m3","Fill in your name, phone and location");
  el("hreq").disabled=true;
  req("POST","",{action:"request_install",tenant:TENANT,plan_id:hsel,name:n,phone:ph,location:l}).then(function(r){
    el("hreq").disabled=false;if(r.ok)msg("m3","Thank you! We will call you shortly to arrange installation.",1);else msg("m3",r.error||"Failed")})}
function payBill(){var a=el("acct").value,ph=el("aphone").value;if(!a||!ph)return msg("m4","Enter your account number and phone");
  el("apay").disabled=true;
  req("POST","",{action:"pay_account",tenant:TENANT,account_no:a,phone:ph}).then(function(r){el("apay").disabled=false;
    if(r.payment_id)msg("m4","Check your phone and enter your M-Pesa PIN to pay KES "+Number(r.amount).toFixed(0)+". Your service renews automatically.",1);
    else msg("m4",r.error||"Failed")})}
function voucher(){req("POST","",{action:"voucher",tenant:TENANT,code:el("code").value,mac:MAC}).then(function(r){
  if(r.ok)login(r.username,r.password);else msg("m2",r.error||"Invalid voucher")})}
</script></body></html>`;
}

const simple = (c: PortalConfig, title: string, body: string, head = "") =>
  `<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">${head}
<title>${title}</title><style>${css(safeColor(c.color))}</style></head><body><header><h1>${h(c.ispName)}</h1></header><main><div class="card">${body}</div></main></body></html>`;

export function portalFiles(c: PortalConfig): Record<string, string> {
  return {
    "login.html": loginHtml(c),
    "alogin.html": simple(c, "Connected",
      `<h2>You're online ✓</h2><p>Welcome $(username). Time left: $(session-time-left)</p><a class="go" href="$(link-redirect)">Continue</a>`,
      `<meta http-equiv="refresh" content="3; url=$(link-redirect)">`),
    "status.html": simple(c, "Status",
      `<h2>Connected</h2><p>User: <b>$(username)</b><br>IP: $(ip)<br>Time left: $(session-time-left)<br>Used: $(bytes-in-nice) down / $(bytes-out-nice) up</p>
       <form action="$(link-logout)" method="post"><input type="hidden" name="erase-cookie" value="on"><button class="go">Log out</button></form>`,
      `<meta http-equiv="refresh" content="60">`),
    "logout.html": simple(c, "Logged out", `<h2>Logged out</h2><p>Session time: $(uptime)</p><a href="$(link-login)">Log in again</a>`),
    "error.html": simple(c, "Error", `<h2>Error</h2><p>$(error)</p><a href="$(link-login)">Back</a>`),
    "redirect.html": `<html><head><meta http-equiv="refresh" content="0; url=$(link-redirect)"></head><body></body></html>`,
    "rlogin.html": `<html><head><meta http-equiv="refresh" content="0; url=$(link-redirect)"></head><body></body></html>`,
  };
}
