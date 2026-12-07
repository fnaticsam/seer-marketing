const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const html=fs.readFileSync(path.join(__dirname,'../public/betastatus.html'),'utf8');
test('beta status page is served at /betastatus with its own canonical URL',()=>{
 assert.match(html,/<link rel="canonical" href="https:\/\/seer\.coach\/betastatus" \/>/);
 assert.match(html,/<h1>/);
});
test('beta status page sends signups to the home page waitlist and carries no keys',()=>{
 assert.ok(html.includes('href="/#join"'));
 assert.ok(!/supabase|apikey|eyJ/i.test(html));
});
test('beta status page honours reduced motion',()=>{
 assert.match(html,/prefers-reduced-motion:reduce\)\{\*\{animation:none!important;transition:none!important\}\}/);
});
