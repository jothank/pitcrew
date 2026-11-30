<img src="assets/pitcrew.png" alt="Ícone do PitCrew" width="96">

# PitCrew

**Revisão para o Windows 10 e 11. Toda mudança pode ser desfeita.**

[English](README.md)

> **Beta (0.1.2).** O PitCrew ainda está em beta. Deixe marcada a opção de ponto de
> restauração ao aplicar e conte o que der errado em [Issues](https://github.com/jothank/pitcrew/issues).

O PitCrew é uma ferramenta gratuita e de código aberto para cuidar do Windows: ajustes de
privacidade e desempenho, limpeza de disco, remoção de apps de fábrica e atualização de drivers
pelo Windows Update, tudo numa janela só.

![PitCrew](docs/screenshot-pt-BR.png)

**Vídeo** (7 minutos): o que o PitCrew faz e como usar. Clique para assistir no YouTube.

<a href="https://www.youtube.com/watch?v=-7_mUV2bkMo"><img src="https://img.youtube.com/vi/-7_mUV2bkMo/maxresdefault.jpg" alt="Vídeo: Deixe o Windows mais rápido e privado SEM RISCO: conheça o PitCrew" width="560"></a>

## Princípios

- **Só efeito real.** Cada ajuste tem efeito documentado e aponta para a fonte, normalmente o
  Microsoft Learn. "Otimizações" populares que não mudam nada, ou que enfraquecem a segurança,
  ficam de fora de propósito: veja [docs/NOT-INCLUDED.md](docs/NOT-INCLUDED.md).
- **Tudo pode ser desfeito.** Antes de mudar algo, o PitCrew anota exatamente o que havia (inclusive
  "esse valor não existia"). O Desfazer devolve isso e não mexe no que você mesmo mudou depois.
  Antes de aplicar, o PitCrew oferece criar um ponto de restauração (já marcado).
- **Nada vem marcado.** Você vê o estado atual de cada item e escolhe o que mudar. A análise
  automática só marca as recomendações depois que você escolhe um perfil e pede, e você revisa
  tudo antes de qualquer coisa rodar.
- **Linguagem simples.** Cada item diz o que faz e o que você perde.
- **Sem telemetria, sem anúncios, sem baixar código desconhecido.**

## O que faz

| Área | O que faz |
|---|---|
| Painel | A primeira página: o PC num relance (Windows, processador, memória, discos, última inicialização completa), a memória em uso, o que o PitCrew mudou e continua valendo, cada mudança antes e agora, e totais daí em diante (espaço liberado, apps removidos, drivers instalados, ajustes aplicados). Só fatos: sem nota |
| Monitor ao vivo | Processador (e cada núcleo), memória, placa de vídeo (cada motor, memória de vídeo e, na NVIDIA, temperatura), rede e discos agora, e os programas que mais usam o processador. Lido a cada 2 segundos só com a página aberta; não muda nada |
| Análise automática | Escolha um perfil (Essencial, Jogos, Mais privacidade) e o PitCrew lista o que ajustaria, limparia, removeria e tiraria da inicialização, cada item dizendo como volta atrás. Só vêm marcados os ajustes seguros (que dá para desfazer) e a limpeza (que não dá); você desmarca o que não quiser, confirma que a escolha é sua e aplica tudo de uma vez |
| Busca rápida | Ctrl+K (ou a caixa no topo) acha qualquer página ou ajuste pelo nome, sem ligar para acento ou maiúscula, e abre. Ela só abre páginas: nada é aplicado por ela |
| Instalar apps | 57 apps conhecidos em 8 categorias e 5 kits prontos (essenciais, jogos, trabalho, programação, criação); o kit só marca os apps. O PitCrew instala os marcados um a um com o winget, da fonte oficial de cada fabricante. Abrir a página não acessa a internet |
| Aparência | Claro, escuro ou igual ao Windows; tamanho da interface de 90 a 125%; seis cores de destaque |
| Desempenho | Planos de energia (PC de mesa), hibernação e Inicialização Rápida, gravação de jogos, aceleração do mouse, jogos em janela, agendamento de GPU, apps em segundo plano e mais |
| Privacidade | Dados de diagnóstico, serviço e tarefas de telemetria, anúncios e sugestões, Copilot, Recall, Widgets, localização, coleta de dados do Edge/Firefox/Brave e mais |
| Explorer e barra de tarefas | Extensões de arquivo, menu de contexto clássico, alinhamento e botões da barra, Finalizar tarefa, modo escuro e mais |
| Inicialização | Ligar ou desligar os programas que abrem com o Windows, do mesmo jeito que o Gerenciador de Tarefas, e as tarefas agendadas que abrem um programa ao entrar ou ao ligar o PC (que o Gerenciador de Tarefas não mostra). Serviços automáticos de outros fabricantes e extensões de navegador (Chrome, Edge, Brave, Firefox) aparecem também, só para ver |
| Predefinições e perfis | "Essencial", "Jogos" e "Mais privacidade" só marcam os itens para você conferir; exporte o que está aplicado num PC e importe em outro |
| Limpeza | Temporários, downloads do Windows Update, cache da Otimização de Entrega, relatórios de erro, despejos de travamento e Lixeira, mostrando o tamanho antes. Limpeza semanal opcional dos temporários com mais de um dia, desligada até você ligar (só na cópia instalada) |
| Espaço em disco | O que ocupa cada disco, pasta por pasta (clique para entrar) e num mapa de blocos do tamanho do espaço, por tipo de arquivo e os maiores arquivos, os arquivos duplicados de 1 MB ou mais (só para ver, com "Mostrar" no Explorador) e o que cresceu desde a última leitura (como administrador), com "Abrir" no Explorador. Só lê: não apaga nada; não segue junções, conta à parte os arquivos do OneDrive que estão só na nuvem e pode ser cancelado |
| Memória | Quanto da RAM está em uso e quais programas usam mais, com um jeito educado de fechá-los (como clicar no X); agenda o teste de memória do próprio Windows. Sem "limpador de RAM": veja o motivo em [docs/NOT-INCLUDED.md](docs/NOT-INCLUDED.md) |
| Modo jogo | Para uma sessão de jogo: plano de energia Alto desempenho, indexação da pesquisa pausada e os apps que você marcar fechados. Um clique, ou fechar o PitCrew, devolve o plano e a indexação; se o PitCrew fechar no meio, a próxima abertura devolve. Não usa o Histórico e não reabre apps fechados |
| Manutenção | Reparar arquivos do sistema (DISM + SFC), remover arquivos antigos de atualizações, otimizar unidades (TRIM no SSD, desfragmentação no HD), procurar erros nas unidades (só leitura), saúde dos discos, limpar o cache de DNS, backup de todos os drivers, redefinir a rede (Winsock e TCP/IP) e redefinir o Windows Update (a pasta de downloads é renomeada, nunca apagada) |
| Apps de fábrica | Remover ou reinstalar 30 apps pré-instalados, cada um marcado "pode remover" ou "leia antes de remover" |
| Remover programas | Programas instalados removidos pelo próprio desinstalador, um de cada vez; o que eles deixam para trás (pastas, atalhos, chaves do registro) vai para a quarentena, de onde dá para restaurar ou apagar de vez. Programas instalados só para uma conta, ou com o desinstalador numa pasta que qualquer um altera, vão para Configurações > Apps em vez de rodar como administrador |
| Atualizar programas | Programas instalados com versão nova no winget (o gerenciador de pacotes da Microsoft) e as atualizações de software que o Windows Update oferece a este PC (sem drivers, versão nova do Windows ou prévias opcionais), atualizados de uma vez quando você os marca; um botão abre a página de atualizações da própria Microsoft Store. O PitCrew não baixa nada: o winget busca cada instalador no endereço do catálogo dele e confere o arquivo. Só consulta a internet quando você clica. Atualizações não dá para desfazer pelo PitCrew |
| Drivers | Drivers do Windows Update, conferindo se cada um é mesmo mais novo, com backup dos trocados e link do fabricante da placa-mãe |
| Energia dos dispositivos | Todos os dispositivos que o Windows pode desligar para economizar energia (Wi-Fi, rede, Bluetooth, teclado, mouse, USB) numa lista só: deixe sempre ligados os que caem, com Desfazer. É a mesma opção da aba Gerenciamento de Energia do Gerenciador de Dispositivos |
| Segurança e privacidade | Antivírus, firewall, Inicialização Segura, TPM, BitLocker, UAC, integridade da memória e Controle Inteligente de Aplicativos ligados ou não; dias desde a última atualização do Windows; quais apps usaram câmera, microfone e localização, e quando; quais programas esperam conexões da rede. Só fatos lidos do Windows: sem nota, nada é mudado |
| Saúde | Como a bateria (desgaste: capacidade de hoje contra a de fábrica, ciclos), os discos (saúde, desgaste do SSD, temperatura, erros), a estabilidade do Windows e o tempo de inicialização vêm se saindo nas últimas semanas, em gráficos, pelo que o próprio Windows registra. Só fatos: sem nota, nada é mudado |
| Restauração | Ver os pontos existentes, criar um agora, abrir a Restauração do Sistema; antes de aplicar, o PitCrew oferece criar um (já marcado) |
| Histórico | Tudo o que o PitCrew mudou, com Desfazer |

Cada ajuste e sua fonte estão em [docs/CATALOG.md](docs/CATALOG.md) (gerado a partir do código); o
que vem a seguir está em [docs/TWEAKS.md](docs/TWEAKS.md).

## Baixar e usar

1. Baixe o `PitCrew-<versão>.zip` mais recente em [Releases](https://github.com/jothank/pitcrew/releases).
2. Clique com o botão direito no zip, escolha **Extrair tudo...** e depois **Extrair**.
3. Na pasta que abrir, entre na pasta **PitCrew**. Depois, escolha:
   - **Instalar:** clique com o botão direito em **`Install.bat`** e escolha **Executar como
     administrador**. O PitCrew vai para `C:\Program Files\PitCrew`,
     com um atalho na área de trabalho e no menu Iniciar, e pode ser removido em Configurações >
     Aplicativos, como qualquer outro programa.
   - **Ou usar sem instalar:** dê dois cliques em **`PitCrew.exe`**. Nada é instalado: o PitCrew
     roda a partir dessa pasta.
4. O Windows pede permissão de administrador. Responda **Sim** para fazer mudanças, ou **Não**
   para só olhar (modo somente leitura). Aberto pelo atalho, o pedido cita o Windows PowerShell,
   que é quem roda os scripts do PitCrew.

Para atualizar, faça o mesmo com o zip novo: o `Install.bat` substitui a cópia instalada e mantém o
histórico de desfazer. O PitCrew pode avisar quando sair uma versão nova: ele pergunta na primeira
vez que abre.

**Apareceu "O Windows protegeu o computador"?** O PitCrew ainda não tem assinatura digital, então o
SmartScreen avisa como faz com qualquer programa novo de editor desconhecido. Clique em **Mais
informações** e depois em **Executar assim mesmo**. Dá para conferir o download antes: o SHA-256
do zip fica publicado ao lado dele, e o `PitCrew.exe` é só um lançador pequeno, com o código em
[`tools/launcher/PitCrew.cs`](tools/launcher/PitCrew.cs).

**Bloqueado pelo Controle Inteligente de Aplicativos ou pelo antivírus?** O Controle Inteligente de
Aplicativos (Smart App Control, do Windows 11) bloqueia programas sem assinatura, sem a opção
"executar assim mesmo", e também scripts baixados da internet abertos com dois cliques. Clique com o
botão direito em **`Install.bat`** e escolha **Executar como administrador**: ele instala o PitCrew,
e daí em diante o PitCrew abre normalmente pelo atalho. Não desligue esse controle por causa do
PitCrew: em muitas versões do Windows ele só volta reinstalando o sistema. Uma versão assinada está a caminho: veja a
[política de assinatura de código](#política-de-assinatura-de-código-code-signing-policy).

Pelo PowerShell:

```powershell
.\PitCrew.ps1 -List                              # estado de cada ajuste, não muda nada
.\PitCrew.ps1 -Apply privacy.advertising-id      # como administrador
.\PitCrew.ps1 -Undo privacy.advertising-id
```

Logs e o diário de desfazer ficam em `%ProgramData%\PitCrew`.

## Remover o PitCrew

Primeiro abra o **Histórico** e desfaça o que quiser que volte a ser como era: o PitCrew só
consegue desfazer as mudanças dele enquanto o diário de desfazer existir. Depois:

- se você instalou, remova o **PitCrew** em Configurações > Aplicativos > Aplicativos instalados
  (Aplicativos e recursos no Windows 10);
- se não instalou, apague a pasta do PitCrew.

O diário e os logs continuam em `C:\ProgramData\PitCrew`; apague essa pasta por último, se quiser.

## Idiomas

Inglês, português (Brasil), espanhol, francês, alemão, russo, turco e chinês simplificado. A janela
segue o idioma do Windows (um Windows argentino abre em espanhol, um brasileiro em português) e,
sem idioma compatível, abre em inglês. O idioma escolhido na janela fica guardado. Os temas claro e
escuro também seguem o Windows ou podem ser escolhidos na janela. As listas têm filtro por estado
(aplicados, não aplicados, instalados...) e dá para marcar tudo o que está na tela num clique.

As traduções além de inglês e português foram geradas por máquina. Correções de quem fala esses
idiomas são muito bem-vindas: cada idioma é um arquivo em [`locales/`](locales), e os textos de
cada ajuste ficam junto dele em [`tweaks/`](tweaks).

## Testes e versão para download

```powershell
powershell -File tests\Run-Tests.ps1         # sem dependências; só mexe numa chave de teste do registro
powershell -File tools\Start-Sandbox.ps1      # testar Aplicar/Desfazer de verdade no Windows Sandbox
powershell -File tools\Build-Release.ps1      # testes e depois dist\PitCrew-<versão>.zip a partir do último commit
powershell -STA -File tools\Build-Icon.ps1    # redesenha assets\pitcrew.ico e .png a partir do código
```

A versão para download não precisa de nada além do Windows: o `PitCrew.exe` é compilado com o
compilador C# que vem com o .NET Framework, e o zip sai de um commit pelo `git archive` (o `-Dev`
gera um zip de teste com mudanças ainda sem commit).

Veja [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) para entender o motor e como adicionar um ajuste.
As mudanças de cada versão estão no [CHANGELOG.md](CHANGELOG.md); para relatar um problema de
segurança, veja o [SECURITY.md](SECURITY.md).

## Apoie o projeto

O PitCrew é gratuito e sempre vai ser. Se ele te ajudou, dá para apoiar com qualquer valor pelo
Pix: aponte a câmera do app do banco para o código ou use a chave abaixo. O mesmo código está na
tela Sobre.

<img src="assets/pix-qr.png" alt="QR Code do Pix" width="180">

Chave Pix: `7405c643-a1be-43dc-97f3-ee468160668a`

## Política de assinatura de código (Code signing policy)

"Free code signing provided by [SignPath.io](https://about.signpath.io), certificate by
[SignPath Foundation](https://signpath.org)": assinatura de código gratuita da SignPath.io, com
certificado da SignPath Foundation. *Ainda não aprovada: até a SignPath Foundation aprovar o
projeto, o `PitCrew.exe` vai sem assinatura.*

- **O que é assinado:** só o `PitCrew.exe`, e só quando ele foi compilado a partir deste repositório
  pelo [GitHub Actions](.github/workflows/build.yml) para uma versão marcada (tag). Cada pedido de
  assinatura é aprovado à mão. Os detalhes estão em [docs/SIGNING.md](docs/SIGNING.md).
- **Equipe:**
  - Quem escreve e revisa o código: [Jonathan Costa](https://github.com/jothank).
  - Quem aprova as assinaturas: [Jonathan Costa](https://github.com/jothank).
- **Privacidade:** este programa não envia nenhuma informação para outros sistemas na rede, a não ser
  quando pedido pelo usuário ou por quem instala ou opera o programa. O PitCrew só acessa a internet
  quando você pede: para procurar drivers no Windows Update, reinstalar um app de fábrica pela
  Microsoft Store, abrir um link no navegador ou procurar uma versão nova. Na primeira vez que abre,
  o PitCrew pergunta se pode procurar (a resposta pode ser mudada na tela Sobre). Com sim, ele lê a
  lista pública de versões no GitHub ao abrir, no máximo uma vez por dia, e não envia nada sobre você
  ou o PC (o GitHub vê um pedido comum, como a visita a uma página).

## Autor

Feito por **Jonathan Costa**, engenheiro de dados:
[GitHub](https://github.com/jothank) · [LinkedIn](https://www.linkedin.com/in/jothank/).
O PitCrew começou como um pequeno script para atualizar os drivers do meu PC e foi crescendo.

## Licença e créditos

MIT © 2026 Jonathan Costa. Antes de escrever o PitCrew estudamos outras ferramentas de código
aberto; o que aproveitamos de cada uma e por quê está em [docs/RESEARCH.md](docs/RESEARCH.md).
Nenhum código foi copiado de projetos GPL.
