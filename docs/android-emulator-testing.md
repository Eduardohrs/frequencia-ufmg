# Testar o app Android no emulador

O APK de produção usa App Check com **Play Integrity**, que só aprova aparelhos
reais. Em qualquer emulador as chamadas ao backend (catálogo de materiais,
conexão UFMG, sincronização) ficam retidas no cliente; o login Google e as
leituras do Firestore funcionam. Para testar o fluxo completo no emulador é
preciso um build local com o provedor de **depuração** e um token registrado.

## Imagem do emulador

- Use uma imagem **Google Play** (`system-images;android-35;google_apis_playstore;x86_64`).
  Imagens `google_apis` sem Play Store têm Google Play services antigo (23.x),
  que não entende a solicitação Google ID do login ("Failed to parse
  BeginGetCustomCredentialOption") e não pode ser atualizado.
- AVD usado em 01/12/2026: `fu_play_api35` (6 núcleos, 4 GB, GPU host, WHPX,
  `hw.keyboard = yes`).

## Build só para o emulador

```bash
cd apps/client
flutter build apk --release \
  --dart-define=ENABLE_PYTHON_BACKEND=true \
  --dart-define=ENABLE_PYTHON_SCHEDULE_WRITES=true \
  --dart-define=ENABLE_PYTHON_SESSION_WRITES=true \
  --dart-define=ENABLE_PYTHON_OVERVIEW_READS=true \
  --dart-define=PYTHON_BACKEND_ORIGIN=https://starter-function-59hl.nyc.appwrite.run \
  --dart-define=FIREBASE_APP_CHECK_ANDROID_DEBUG_PROVIDER=true
```

- `FIREBASE_APP_CHECK_ANDROID_DEBUG_PROVIDER` **nunca** entra no workflow de
  produção; o APK publicado continua com Play Integrity.
- O build local é assinado com a chave de depuração cujo SHA-1 já está
  cadastrado no app Android do Firebase (necessário para o login Google).
- Como o `versionCode` local é 1, desinstale o APK de produção antes de instalar.

## Token de depuração do App Check

1. Abra o app no emulador e entre; o primeiro pedido ao backend gera o token e o
   registra no logcat ("Failed to exchange debug token (…)"). Não cole o token
   em issues, PRs ou chats.
2. Firebase Console → App Check → Apps → `frequencia_ufmg (android)` → ⋮ →
   **Gerenciar tokens de depuração** → **Adicionar token de depuração**.
   Nome: o AVD (ex.: `Emulator fu_play_api35`).

### Revogar

No mesmo diálogo (**Gerenciar tokens de depuração**), apague o token pelo nome.
Revogue quando o AVD for apagado ou se o token vazar; quem tem o token passa no
App Check como se fosse o app.
