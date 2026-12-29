import {build} from 'esbuild'
import {readFileSync,writeFileSync} from 'node:fs'
const read=name=>readFileSync(name,'utf8')
const result=await build({entryPoints:['plugin.js'],bundle:true,minify:true,write:false,platform:'browser',target:'safari15',legalComments:'none'})
const js=result.outputFiles[0].text
if(/<\/script/i.test(js)) throw Error('Invalid inline script')
const html=read('index.html').replace('<script src="/plugin.js"></script>',()=>'<script>'+js+'</script>')
writeFileSync('even-g2.html',html)
writeFileSync('even-g2-LICENSES.txt',[
 '@evenrealities/even_hub_sdk 0.0.16 and @evenrealities/pretext 0.1.4 (MIT)',
 read('node_modules/@evenrealities/even_hub_sdk/LICENSE'),
 '@noble/ciphers 1.3.0',
 read('node_modules/@noble/ciphers/LICENSE')
].join('\n'))
