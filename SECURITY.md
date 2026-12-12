# セキュリティポリシー

脆弱性を見つけたら、公開の Issue には書かず、GitHub の [Private vulnerability reporting](../../security/advisories/new) から報告してください。

- 対象は `main` の最新コミットです。
- 本リポジトリには秘密・利用者固有の情報を置きません。呼び出し側は、秘密を `secrets` から `env` で渡してください。
