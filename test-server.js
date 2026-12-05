#!/usr/bin/env node
/**
 * ESP32 Trojan 服务端联通性验证脚本
 * 用法：node test-server.js <host> <port> <sni> <password> [targetHost] [targetPort]
 * 示例：node test-server.js trojan.xxx.com 443 trojan.xxx.com mypassword example.com 80
 */

const net = require('net');
const tls = require('tls');
const crypto = require('crypto');

const [, , host, port, sni, password, targetHost = 'example.com', targetPort = 80] = process.argv;
if (!host || !port || !sni || !password) {
  console.error('用法: node test-server.js <host> <port> <sni> <password> [targetHost] [targetPort]');
  process.exit(1);
}

const pwdHex = crypto.createHash('sha256').update(password).digest('hex');
const tPort = parseInt(targetPort);
const hb = Buffer.from(targetHost);
const frame = Buffer.concat([
  Buffer.from(pwdHex + '\r\n', 'ascii'),
  Buffer.from([0x01, 0x03, hb.length]),
  hb,
  Buffer.from([(tPort >> 8) & 0xff, tPort & 0xff]),
  Buffer.from('\r\n\r\n', 'ascii')
]);

console.log(`测试 ${host}:${port} SNI=${sni} password=${password}`);
console.log(`目标: ${targetHost}:${tPort}`);
console.log(`密码 SHA256: ${pwdHex}`);
console.log('');

const start = Date.now();
const s = net.connect(host, parseInt(port), () => {
  const tcpT = Date.now() - start;
  console.log(`✅ TCP 连接成功 (${tcpT}ms)`);

  const t = tls.connect({ socket: s, servername: sni, rejectUnauthorized: false });

  t.on('secureConnect', () => {
    const cert = t.getPeerCertificate();
    const cn = cert && cert.subject ? cert.subject.CN : '?';
    const tlsT = Date.now() - start - tcpT;
    console.log(`✅ TLS 握手成功 (${tlsT}ms), 证书 CN=${cn}`);

    t.write(frame);
    console.log(`📤 Trojan 帧已发送 (${frame.length} bytes)`);
    console.log('⏳ 等待服务器响应（1.5 秒静默 = 成功）...');

    let gotData = false;

    // 1.5 秒静默判定成功
    const silTimer = setTimeout(() => {
      if (!gotData) {
        console.log('');
        console.log('🎉 TUNNEL OK！Trojan 服务端正常工作');
        console.log(`⏱️  总耗时: ${Date.now() - start}ms`);

        // 再尝试发真实 HTTP 请求验证数据转发
        console.log('');
        console.log('🔍 测试真实数据转发（发 HTTP GET）...');
        t.write(`GET / HTTP/1.1\r\nHost: ${targetHost}\r\nConnection: close\r\n\r\n`);

        let httpResp = false;
        setTimeout(() => {
          if (!httpResp) {
            console.log('⚠️  没收到目标站的 HTTP 响应（VPS 出口可能被封）');
          }
          t.end();
          s.destroy();
        }, 3000);

        t.on('data', (d) => {
          httpResp = true;
          const str = d.toString('utf8', 0, Math.min(d.length, 300));
          console.log(`📥 收到目标站响应 (${d.length} bytes): ${str.split('\r\n')[0]}`);
        });
      }
    }, 1500);

    t.on('data', (d) => {
      gotData = true;
      clearTimeout(silTimer);

      const firstByte = d[0];
      const isHTTP = firstByte === 0x48 && d.length >= 4 &&
        d[1] === 0x54 && d[2] === 0x54 && d[3] === 0x50;

      console.log('');
      console.log(`❌ 服务器返回了 ${d.length} 字节（Trojan 服务端不该返回任何东西！）`);

      if (isHTTP) {
        const str = d.toString('utf8', 0, Math.min(d.length, 200));
        console.log('类型: HTTP 响应（nginx/http{} 拦截或密码错误）');
        console.log('内容:', str.split('\r\n')[0]);
        if (str.includes('400') && str.includes('Bad Request')) {
          console.log('💡 诊断: 443 端口上跑的是 nginx http{}，不是 Trojan TCP 服务');
        }
      } else {
        const hex = d.toString('hex', 0, Math.min(d.length, 32));
        console.log('类型: Trojan 二进制错误包');
        console.log('Hex:', hex);
        console.log('💡 诊断: 密码错误 或 目标连接失败');
      }

      t.end();
      s.destroy();
    });

    t.on('close', () => {
      // 正常结束
    });
  });

  t.on('error', (e) => {
    console.error('❌ TLS 错误:', e.message);
    s.destroy();
  });
});

s.on('error', (e) => {
  console.error('❌ TCP 错误:', e.message);
});

s.setTimeout(10000, () => {
  console.error('❌ TCP 连接超时 (10s)');
  s.destroy();
});
