// scripts/ci/lib/aws-sigv4.mjs のテスト。
// AWS 公開の SigV4 テストスイート（aws-sig-v4-test-suite）の get-vanilla と、セッショントークン付きの固定入力で検査する。
// Run: node --test scripts/ci/lib/aws-sigv4.test.mjs
import assert from 'node:assert/strict';
import { test } from 'node:test';

import { signRequest } from './aws-sigv4.mjs';

const VANILLA_CREDS = {
  accessKeyId: 'AKIDEXAMPLE',
  secretAccessKey: 'wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY',
};

test('AWS 公開テストスイート get-vanilla の署名を再現する', () => {
  const headers = signRequest({
    method: 'GET',
    url: 'https://example.amazonaws.com/',
    region: 'us-east-1',
    service: 'service',
    credentials: VANILLA_CREDS,
    date: new Date('2015-08-30T12:36:00Z'),
  });
  assert.equal(headers['x-amz-date'], '20150830T123600Z');
  assert.equal(
    headers.authorization,
    'AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, SignedHeaders=host;x-amz-date, Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31'
  );
});

test('クエリはキー順に並べて署名し、セッショントークンを署名対象のヘッダーに含める', () => {
  const base = {
    method: 'POST',
    region: 'ap-northeast-1',
    service: 'codeartifact',
    credentials: { ...VANILLA_CREDS, sessionToken: 'SESSION' },
    date: new Date('2026-12-08T00:00:00Z'),
  };
  const a = signRequest({
    ...base,
    url: `https://codeartifact.ap-northeast-1.amazonaws.com/v1/authorization-token?domain=libratech&domain-owner=${'4'.repeat(12)}&duration=3600`,
  });
  const b = signRequest({
    ...base,
    url: `https://codeartifact.ap-northeast-1.amazonaws.com/v1/authorization-token?duration=3600&domain-owner=${'4'.repeat(12)}&domain=libratech`,
  });
  assert.equal(a.authorization, b.authorization);
  assert.equal(a['x-amz-security-token'], 'SESSION');
  assert.match(
    a.authorization,
    /SignedHeaders=host;x-amz-date;x-amz-security-token,/
  );
  const c = signRequest({
    ...base,
    credentials: { ...base.credentials, sessionToken: 'OTHER' },
    url: `https://codeartifact.ap-northeast-1.amazonaws.com/v1/authorization-token?domain=libratech&domain-owner=${'4'.repeat(12)}&duration=3600`,
  });
  assert.notEqual(a.authorization, c.authorization);
});

test('返すヘッダーに host を含めない（fetch が URL から付ける）が、署名の対象には host を含める', () => {
  const h = signRequest({
    method: 'GET',
    url: 'https://example.amazonaws.com/',
    region: 'us-east-1',
    service: 'service',
    credentials: VANILLA_CREDS,
    date: new Date('2015-08-30T12:36:00Z'),
  });
  assert.equal(
    Object.keys(h).some(k => k.toLowerCase() === 'host'),
    false
  );
  assert.match(h.authorization, /SignedHeaders=host;x-amz-date,/);
});
