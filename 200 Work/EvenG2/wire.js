import {chacha20poly1305} from '@noble/ciphers/chacha'
// CryptoKit combined format. Separate request/response AAD.
const encoder=new TextEncoder()
export function seal(message,key){
 const nonce=crypto.getRandomValues(new Uint8Array(12))
 const ciphertext=chacha20poly1305(key,nonce,encoder.encode('sonar/request')).encrypt(encoder.encode(JSON.stringify(message)))
 return new Uint8Array([...nonce,...ciphertext])
}
export function open(data,key){
 const bytes=chacha20poly1305(key,data.slice(0,12),encoder.encode('sonar/response')).decrypt(data.slice(12))
 return JSON.parse(new TextDecoder().decode(bytes))
}
