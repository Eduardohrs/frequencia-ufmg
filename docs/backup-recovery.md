# Backup e recuperação

## Estado do MVP

Código, configuração e artefatos publicados são recuperáveis pelo GitHub. Dados
acadêmicos têm o Firestore como fonte canônica. As cópias em `SharedPreferences` e
no cache nativo servem para abertura offline, mas podem estar antigas e somem com o
perfil/aplicativo; portanto não são backup.

O projeto permanece sem faturamento. Backup agendado, PITR, restore e exportação
gerenciada do Firestore exigem o plano Blaze e geram operações cobradas. Esses
recursos não fazem parte da estratégia gratuita e não devem ser habilitados por uma
automação ou mudança de infraestrutura implícita.

## Proteção temporária

Antes de migrações ou operações potencialmente destrutivas:

1. não executar testes de escrita contra produção;
2. registrar uma cópia privada, ignorada pelo Git, do estado acadêmico relevante;
3. verificar contagem de disciplinas, grades, sessões, frequências e avaliações;
4. ensaiar qualquer transformação apenas no emulador com dados sintéticos;
5. após a mudança, comparar contagens e amostras somente por leitura.

A cópia privada atual é um auxílio de recuperação, não um backup contínuo: seu ponto
conhecido é 05/10/2026 e mudanças posteriores não estão cobertas por ela. Assim, o
MVP ainda não promete RPO ou RTO.

## Exportação e restauração pelo usuário (sessão 57)

Em Ajustes → "Seus dados":

- **Exportar meus dados** gera `frequencia-ufmg-backup-AAAA-MM-DD.json` com as
  disciplinas, horários semanais e aulas/frequências digitados no app
  (`format: frequencia-ufmg-export`, `version: 1`). Snapshots re-derivados do
  Moodle/SIGA, estado de sincronização, credenciais, tokens e logs não entram.
- O arquivo carrega `sha256` do bloco `data` em forma canônica (chaves
  ordenadas). Arquivo truncado, adulterado, de outro formato/versão, com IDs
  repetidos ou inválidos, ou fora do esquema do Firestore é recusado antes de
  qualquer escrita (validação pelos próprios `fromFirestore`).
- **Restaurar de um backup** mostra uma prévia (disciplinas novas, atualizadas
  e sem mudança; horários e aulas) e só grava após confirmação. Cada registro é
  gravado pelo ID original, então repetir a restauração produz o mesmo estado;
  o que existe só na conta é mantido. O backup não carrega UID, então nunca
  mistura contas: grava sempre na conta logada.

## Exclusão da conta (sessão 57)

Ajustes → "Excluir conta e dados" exige digitar `EXCLUIR`. A ordem permite
repetir após uma falha:

1. `DELETE /v1/account/data` apaga o que só o backend guarda: sessão UFMG,
   token Moodle, rascunhos de cadastro e pendências de grade (Appwrite).
2. O app apaga toda a árvore `users/{uid}` no Firestore (cada disciplina e suas
   subcoleções, estados de sincronização, credenciais, evidências, caixa
   Moodle) e, por último, os logs operacionais. As regras permitem ao dono
   apagar `syncJobs`, `syncProgress`, logs e evidências de credencial para isso.
3. Limpa o aparelho: senha UFMG salva (Keystore) e `SharedPreferences`.
4. Exclui a identidade no Firebase Auth (pode pedir para confirmar a conta
   Google se o login não for recente) e volta para a tela de entrada.

A conta UFMG, o SIGA e o Moodle não são alterados.

## Gate antes do beta

A sessão de privacidade e recuperação deve entregar uma exportação versionada dos
dados do usuário, sem tokens ou logs; checksum e validação estrita antes de aceitar
o arquivo; prévia das mudanças; restauração idempotente e explícita; teste de
round-trip e de arquivo truncado/adulterado; exclusão integral; e um ensaio de
recuperação em ambiente isolado. A restauração nunca deve misturar UIDs nem substituir
produção silenciosamente.

Se no futuro houver autorização explícita para Blaze, backup gerenciado pode ser
avaliado como camada adicional, não como substituto da exportação portátil do
usuário.
