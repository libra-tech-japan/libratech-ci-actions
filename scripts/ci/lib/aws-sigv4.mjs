/**
 * AWS Signature Version 4 の最小実装。node 標準の node:crypto だけで動き、aws CLI や SDK を要しない。
 * 本文の無い（または空の）リクエストを、host・x-amz-date（・x-amz-security-token）だけを署名対象にして署名する。
 */
import { createHash, createHmac } from 'node:crypto';

const sha256Hex = data => createHash('sha256').update(data).digest('hex');
const hmac = (key, data) => createHmac('sha256', key).update(data).digest();
const encodeRfc3986 = s =>
  encodeURIComponent(s).replace(
    /[!'()*]/g,
    c => `%${c.charCodeAt(0).toString(16).toUpperCase()}`
  );

/**
 * @returns {Record<string, string>} fetch へそのまま渡せる署名済みヘッダー（小文字のキー）
 */
export function signRequest({
  method,
  url,
  region,
  service,
  credentials,
  body = '',
  date = new Date(),
}) {
  const u = new URL(url);
  const amzDate = date.toISOString().replace(/[:-]|\.\d{3}/g, '');
  const day = amzDate.slice(0, 8);
  const headers = { host: u.host, 'x-amz-date': amzDate };
  if (credentials.sessionToken)
    headers['x-amz-security-token'] = credentials.sessionToken;
  const signedHeaders = Object.keys(headers).sort().join(';');
  const canonicalHeaders = Object.keys(headers)
    .sort()
    .map(k => `${k}:${headers[k]}\n`)
    .join('');
  const canonicalQuery = [...u.searchParams]
    .map(([k, v]) => [encodeRfc3986(k), encodeRfc3986(v)])
    .sort(([a, x], [b, y]) => (a === b ? (x < y ? -1 : 1) : a < b ? -1 : 1))
    .map(([k, v]) => `${k}=${v}`)
    .join('&');
  const canonicalRequest = [
    method,
    u.pathname || '/',
    canonicalQuery,
    canonicalHeaders,
    signedHeaders,
    sha256Hex(body),
  ].join('\n');
  const scope = `${day}/${region}/${service}/aws4_request`;
  const stringToSign = [
    'AWS4-HMAC-SHA256',
    amzDate,
    scope,
    sha256Hex(canonicalRequest),
  ].join('\n');
  const kSigning = hmac(
    hmac(
      hmac(hmac(`AWS4${credentials.secretAccessKey}`, day), region),
      service
    ),
    'aws4_request'
  );
  const signature = createHmac('sha256', kSigning)
    .update(stringToSign)
    .digest('hex');
  // host は署名にだけ使い、返すヘッダーからは外す（fetch が URL から Host を付けるため、明示すると食い違いうる）
  const { host: _signedHost, ...sendHeaders } = headers;
  return {
    ...sendHeaders,
    authorization: `AWS4-HMAC-SHA256 Credential=${credentials.accessKeyId}/${scope}, SignedHeaders=${signedHeaders}, Signature=${signature}`,
  };
}
