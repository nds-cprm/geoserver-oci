# GeoServer Container Image

Uma implementação personalizada do GeoServer, compilada diretamente do código-fonte e servida pelo Tomcat 9.

Autor: Carlos Eduardo Mota

## Tags

Publicadas em `docker.io/ndscprm/geoserver` pelos workflows do repositório, para amd64 e arm64:

| Tag | Exemplo | Descrição |
| --- | --- | --- |
| `<versão>-java<N>` | `2.28.6-java17` | Versão do GeoServer com o Java 11 ou 17. Republicada a cada build |
| `<versão>-java<N>-<AAAAMMDD-HHmmss>` | `2.28.6-java17-20261204-033710` | Um build específico, que não muda |
| `<versão>` | `2.28.6` | A mesma imagem de `<versão>-java17`; nas versões que só existem com Java 11 (2.24.2, 2.26.4), a de `-java11` |

## Uso

```bash
docker run -d --name geoserver -p 8080:8080 -v geoserver-data:/srv/geoserver/data ndscprm/geoserver:2.28.6-java17
```

A interface fica em `http://localhost:8080/geoserver/web/` (usuário `admin`, senha `geoserver`: troque na primeira entrada).

## Usuário e permissões

A imagem roda com o UID 1000 e o grupo 0 (`USER 1000:0`), sem usuário criado no `/etc/passwd`. Também roda com um UID arbitrário do grupo 0, como no OpenShift: tudo o que a imagem grava pertence ao grupo 0 e é gravável por ele.

A home de qualquer UID é a variável `HOME` (padrão `/tmp`). A JVM não lê essa variável, então o entrypoint a passa como `-Duser.home` (por último no `CATALINA_OPTS`, prevalecendo sobre um `user.home` das opções). Para apontar a home para um volume, troque o `HOME`.

Nem o UID 1000 nem um UID arbitrário têm entrada no `/etc/passwd`. O entrypoint registra o UID em uso pelo [nss_wrapper](https://cwrap.org/nss_wrapper.html) como `geoserver`, com home em `HOME` e arquivos `passwd`/`group` criados em `/tmp` (`LD_PRELOAD`). Sem isso, o `whoami` falha e a JVM recebe `user.name` igual a `?`. Se `/tmp` não for gravável, o GeoServer inicia sem o nss_wrapper e mostra um aviso.

O entrypoint aplica `umask 0007` (variável `UMASK`): os arquivos criados pelo GeoServer no diretório de dados e no cache do GeoWebCache ficam graváveis pelo grupo, então outro UID do mesmo grupo (outro pod, outro UID depois de uma reinstalação) continua usando o volume. O `catalina.sh` do Tomcat lê a mesma variável.

Volumes criados por versões anteriores da imagem, que rodavam como root, podem ter arquivos do root sem escrita para o grupo. Corrija uma vez, antes de usar esta versão:

```bash
docker run --rm --user 0 -v geoserver-data:/srv/geoserver/data --entrypoint sh ndscprm/geoserver:2.28.6-java17 \
  -c 'chgrp -R 0 /srv/geoserver/data && chmod -R g=u /srv/geoserver/data'
```

## Filesystem somente leitura

Nada da imagem é alterado no início. O entrypoint gera, a cada início, o contexto do Tomcat (caminho de `GEOSERVER_CONTEXT_PATH`) e o `web.xml` com o filtro de CORS em `conf/Catalina`; o contexto aponta para esse `web.xml` pelo atributo `altDDName`. A imagem grava só nestes caminhos:

| Caminho | Conteúdo |
| --- | --- |
| `/srv/geoserver/data` | diretório de dados do GeoServer (`VOLUME`); também o cache do GeoWebCache, se `GEOWEBCACHE_CACHE_DIR` não apontar para outro lugar |
| `/usr/local/tomcat/conf/Catalina` | contexto e `web.xml` gerados no início |
| `/usr/local/tomcat/logs`, `/usr/local/tomcat/temp`, `/usr/local/tomcat/work` | Tomcat (o `temp` guarda também o banco EPSG do GeoTools) |
| `/tmp` | arquivos temporários, `HOME` (`user.home` da JVM) e arquivos do nss_wrapper |

Com `--read-only`, monte um volume em cada um deles:

```bash
docker run -d --name geoserver -p 8080:8080 --read-only \
  --tmpfs /tmp --tmpfs /usr/local/tomcat/logs --tmpfs /usr/local/tomcat/temp --tmpfs /usr/local/tomcat/work \
  --tmpfs /usr/local/tomcat/conf/Catalina:mode=0770,gid=0 \
  -v geoserver-data:/srv/geoserver/data \
  ndscprm/geoserver:2.28.6-java17
```

Sem o volume em `conf/Catalina`, o container para com uma mensagem que aponta o caminho.

## Variáveis de ambiente

| Variável | Padrão | Descrição |
| --- | --- | --- |
| `JAVA_OPTS` | | Opções da JVM, acrescentadas depois dos padrões da imagem (ver [Opções da JVM](#opções-da-jvm)) |
| `CATALINA_OPTS` | | Opções do Tomcat, acrescentadas depois de `JAVA_OPTS` |
| `GEOSERVER_OPTS` | | Propriedades do GeoServer (`-D...`), acrescentadas depois das padrão |
| `GEOSERVER_DATA_DIR` | `/srv/geoserver/data` | Diretório de dados. Se estiver vazio, recebe a configuração inicial da imagem e as regras de acesso padrão (ver [Segurança da interface e dos dados](#segurança-da-interface-e-dos-dados)) |
| `GEOSERVER_CONTEXT_PATH` | `/geoserver` | Caminho da aplicação: `/` (raiz) ou `/segmento[/segmento...]` (`/a/b` também funciona), cada segmento só com letras, dígitos e `. _ ~ -`. A barra no fim é ignorada. `.`, `..` e `/ROOT` (que o Tomcat serviria na raiz) impedem o início do container, com uma mensagem |
| `GEOSERVER_CONSOLE_DISABLED` | `false` | `true` desliga a interface web (maiúsculas e minúsculas tanto faz; outro valor impede o início). A REST continua; ver [Segurança da interface e dos dados](#segurança-da-interface-e-dos-dados) |
| `GEOSERVER_CORS_ALLOWED_ORIGINS` | `*` | Origens permitidas no CORS: `*`, uma lista separada por vírgulas ou vazio (sem CORS). Ver [CORS](#cors) |
| `GEOSERVER_CSRF_DISABLED` | `false` | `true` desliga a proteção contra CSRF da interface (maiúsculas e minúsculas tanto faz; outro valor impede o início) |
| `GEOSERVER_CSRF_WHITELIST` | | Hosts aceitos pela proteção contra CSRF, separados por vírgula, sem esquema, porta ou caminho. Ver [Segurança da interface e dos dados](#segurança-da-interface-e-dos-dados) |
| `PROXY_BASE_URL` | | Endereço público do GeoServer (lido pelo próprio GeoServer). O host entra na lista do CSRF |
| `GEOSERVER_DISABLE_MARLIN` | `false` | `true` desliga o renderizador Marlin |
| `GEOWEBCACHE_CACHE_DIR` | | Diretório do cache do GeoWebCache: tiles, `geowebcache.xml` (gridsets e blobstores) e `tmp`. Vazio: `gwc/` no diretório de dados. Caminho absoluto, sem espaços; criado se não existir. Sem permissão de escrita, o container não sobe |
| `GEOSERVER_APPSCHEMA_PROPERTIES_FILE` | | Arquivo de propriedades do App-Schema (caminho absoluto, sem espaços; precisa existir e ser legível, senão o container não sobe). Ver [App-Schema](#app-schema) |
| `CLUSTER_CONFIG_SOURCE_DIR` | `/etc/geoserver/cluster` | Onde montar o `cluster.properties` do JMS Cluster (ver [JMS Cluster](#jms-cluster)) |
| `CLUSTER_CONFIG_DIR` | `$GEOSERVER_DATA_DIR/cluster` | Diretório gravável para onde o entrypoint copia a configuração do JMS Cluster |
| `UMASK` | `0007` | Máscara dos arquivos criados (ver [Usuário e permissões](#usuário-e-permissões)) |
| `HOME` | `/tmp` | Home do usuário, passada à JVM como `user.home` (ver [Usuário e permissões](#usuário-e-permissões)) |

## Opções da JVM

O entrypoint monta o `CATALINA_OPTS` nesta ordem: padrões da imagem, `JAVA_OPTS`, `CATALINA_OPTS`, `GEOSERVER_OPTS`, as propriedades das outras variáveis (diretório de dados, CSRF, GeoWebCache...) e `-Duser.home`. As variáveis acrescentam: os padrões continuam valendo, e uma opção repetida pelo usuário prevalece, porque a JVM usa a última. O `JAVA_OPTS` é esvaziado depois de copiado, porque o `catalina.sh` o põe antes do `CATALINA_OPTS`.

| Padrão | Para quê |
| --- | --- |
| `-XX:MaxRAMPercentage=75` com limite de memória no container; `-Xmx4g` sem limite | heap pelo limite do container (sem limite, uma porcentagem seria da memória do nó inteiro). `-Xmx`, `-XX:MaxHeapSize`, `-XX:MaxRAM` ou `-XX:MaxRAMPercentage` do usuário substituem o padrão. O log mostra a escolha |
| `-XX:+ExitOnOutOfMemoryError` | depois de um `OutOfMemoryError`, a JVM sai e o container é reiniciado, em vez de continuar de pé respondendo com erro |
| `-XX:SoftRefLRUPolicyMSPerMB=36000` | objetos em cache guardados em referências *soft* (tiles do JAI, por exemplo) ficam mais tempo antes de a JVM liberá-los (recomendação do GeoServer para produção) |
| `-XX:PerfDataSamplingInterval=500` | amostragem dos contadores de desempenho da JVM a cada 500 ms (menos trabalho que o padrão de 50 ms) |
| `-XX:+UseG1GC`, `-XX:+UseStringDeduplication`, `-XX:InitiatingHeapOccupancyPercent=70` | G1 e o ajuste dele. O G1 é o padrão do Java 11 e 17 só com 2 CPUs ou mais e cerca de 1,8 GB de memória ou mais; abaixo disso (pod com `limits.cpu: 1`, por exemplo), a JVM escolheria o coletor Serial. Saem se as opções escolherem outro coletor (`-XX:+UseParallelGC`...), porque a JVM recusa dois coletores |
| `-Djava.awt.headless=true` | renderização sem servidor gráfico |
| `-Dorg.geotools.referencing.forceXY=true`, `-Dorg.geotools.shapefile.datetime=true`, `-Dgeoserver.login.autocomplete=off`, `-Doracle.jdbc.timezoneAsRegion=false` | propriedades do GeoServer e do GeoTools (ordem dos eixos x/y, datas em shapefile, sem autocompletar no login, fuso nos bancos Oracle) |
| Marlin (`-Xbootclasspath/a:...marlin.jar`, `-Dsun.java2d.renderer=...`) | renderizador mais rápido; `GEOSERVER_DISABLE_MARLIN=true` desliga |

Defina o limite de memória do container: sem ele, o heap vai até 4 GiB, e a memória da JVM fora do heap (metaspace, threads, buffers) soma-se a isso. Os 25% restantes do limite ficam para essa memória.

## CORS

O entrypoint acrescenta ao `web.xml` o filtro de CORS do Tomcat conforme `GEOSERVER_CORS_ALLOWED_ORIGINS`:

| Valor | Efeito |
| --- | --- |
| `*` (padrão) | qualquer site lê as respostas, sem credenciais. Adequado a serviços OWS públicos |
| `https://mapas.exemplo.gov.br,https://outro.exemplo.gov.br` | só essas origens; um pedido com `Origin` fora da lista recebe 403 do Tomcat |
| vazio | sem filtro: o navegador bloqueia as leituras entre sites, e o servidor não recusa nada |

Cada origem é `http(s)://host[:porta]`, sem caminho nem barra no fim; espaços são ignorados. Um valor fora desse formato impede o início do container, com uma mensagem.

O filtro libera os métodos `GET`, `POST`, `HEAD` e `OPTIONS` e os cabeçalhos `Origin`, `Accept`, `X-Requested-With` e `Content-Type` (o POST com XML ou JSON do WFS-T, do WPS e da OGC API funciona), e nunca libera credenciais: cookies e usuário e senha não valem em leituras de outros sites. `PUT` e `DELETE` ficam de fora, porque só a API REST os usa, e a segurança do GeoServer recusa o preflight dela antes do filtro.

Atrás de um proxy com TLS (Ingress, nginx), o Tomcat recebe HTTP e trata a interface aberta em `https://` como outra origem. Com uma lista, inclua nela o endereço público do GeoServer, ou os formulários da interface recebem 403. Com `*` ou vazio, não é preciso.

## Segurança da interface e dos dados

**Proteção contra CSRF.** O GeoServer recusa (400, `Origin does not correspond to request`) um formulário da interface web cujo `Origin` ou `Referer` não tenha o mesmo host do pedido nem um host da lista `GEOSERVER_CSRF_WHITELIST`. A comparação usa só o host: esquema e porta não contam, e subdomínios de um item da lista também passam (`exemplo.gov.br` aceita `geo.exemplo.gov.br`, mas não `outroexemplo.gov.br`). Por isso, a lista recebe só nomes de host (`geo.exemplo.gov.br,www.exemplo.gov.br`); espaços são ignorados, e um item com esquema, porta ou caminho impede o início do container, com uma mensagem (um item assim nunca casaria).

Atrás de um proxy reverso, o Tomcat vê o host interno, e os formulários da interface recebem 400. Informe o endereço público em `PROXY_BASE_URL` (`https://geo.exemplo.gov.br/geoserver`): o entrypoint acrescenta o host dele à lista (um `PROXY_BASE_URL` com `${...}`, que muda a cada pedido, é ignorado aqui). Ou ponha o host público na lista. `GEOSERVER_CSRF_DISABLED=true` desliga a proteção e deixa um aviso no log.

**Cookie de sessão `SameSite=Lax`.** O contexto do Tomcat gerado pelo entrypoint marca os cookies com `SameSite=Lax`. O navegador não manda a sessão da interface em pedidos POST vindos de outros sites, então uma página de fora não consegue usar a sessão de um administrador para gravar pela REST, pelo WFS-T ou pelo GeoWebCache (a proteção contra CSRF só cobre os formulários da interface). Links e GETs de outros sites continuam levando o cookie. Nada muda para a interface, que o próprio GeoServer já não deixa ser aberta num `iframe` de outro site (ver abaixo).

**A interface não abre em `iframe` de outro site.** O GeoServer já responde com `X-Frame-Options: SAMEORIGIN` e `Content-Security-Policy: ... frame-ancestors 'self'` (na interface, na REST, no OWS e no GeoWebCache), então o navegador recusa mostrar a interface de administração dentro de uma página de outro site (proteção contra clickjacking). Só páginas do mesmo endereço podem enquadrá-la, o que a própria interface usa. Não é preciso nada na imagem nem no proxy; não remova esses cabeçalhos no proxy.

**Interface desligada não desliga a administração.** Com `GEOSERVER_CONSOLE_DISABLED=true`, `/web` responde 404, mas a REST (`/rest`), a REST do GeoWebCache (`/gwc/rest`: seed, truncate) e o login (`/j_spring_security_check`) continuam aceitando as credenciais de administrador. Para fechar a REST, por exemplo num nó só de leitura, grave em `security/rest.properties` do diretório de dados uma regra com um papel que ninguém tem; ela vale para `/rest` e `/gwc/rest` (403, também para o administrador), sem afetar os serviços OWS:

```properties
/**;GET,HEAD,POST,DELETE,PUT,PATCH,OPTIONS=ROLE_REST_DISABLED
```

A opção `readOnly` do `cluster.properties` não serve para isso: ela só impede o nó de gravar as mudanças no próprio diretório de dados (para nós que compartilham um diretório), e a REST continua alterando a configuração em memória.

**Regras de acesso aos dados.** Num diretório de dados vazio, o entrypoint cria `security/layers.properties` com as regras do diretório de dados padrão do GeoServer: qualquer um lê (`*.*.r=*`) e só administradores gravam (`*.*.w=GROUP_ADMIN,ADMIN`). Sem esse arquivo, o GeoServer não aplica regra nenhuma, e um pedido WFS-T anônimo pode inserir, alterar e apagar feições. Um diretório de dados existente não é alterado: se faltar o arquivo, o log mostra um aviso; crie as regras em *Security > Data* ou copie o arquivo acima.

## App-Schema

A extensão App-Schema (feições complexas, como GeoSciML e INSPIRE) está na imagem. Os arquivos de mapeamento ficam no diretório de dados, junto do store (`workspaces/<ws>/<store>/`).

* **Propriedades e senhas.** Os `${...}` dos mapeamentos (por exemplo, a senha do banco de origem em `sourceDataStores`) são lidos do arquivo de `GEOSERVER_APPSCHEMA_PROPERTIES_FILE`, que o entrypoint passa como `-Dapp-schema.properties`, e das propriedades de sistema (`-D`). Variáveis de ambiente não são lidas. Monte o arquivo de um Secret:

  ```bash
  docker run -d -v ./app-schema:/etc/geoserver/app-schema:ro \
    -e GEOSERVER_APPSCHEMA_PROPERTIES_FILE=/etc/geoserver/app-schema/app-schema.properties \
    ndscprm/geoserver:2.28.6-java17
  ```

  Não ponha senhas em `GEOSERVER_OPTS` ou `JAVA_OPTS`: o Tomcat grava no log cada argumento da linha de comando (`Command line argument: -D...`), e eles também aparecem em `/proc/1/cmdline`.
* **Schemas remotos.** Os XSD citados nos mapeamentos são baixados para `<diretório de dados>/app-schema-cache` na primeira vez. Sem acesso à internet, deixe o cache pronto no diretório de dados (ou aponte outro com `-Dschema.cache.dir=...`); `-Dschema.cache.download.timeout` ajusta o tempo do download (ms).
* **JMS Cluster.** Os arquivos de mapeamento e o `app-schema-cache` não são objetos do catálogo e não passam pelo JMS: o store chega aos slaves, mas sem o arquivo. Depois de criar ou mudar um mapeamento no master, reinicie os slaves com o diretório de dados do master.

## JMS Cluster

A imagem traz a extensão [JMS Cluster](https://docs.geoserver.org/main/en/user/community/jms-cluster/index.html), configurada por arquivo. Monte o `cluster.properties` (de um ConfigMap ou Secret) em `/etc/geoserver/cluster` (`CLUSTER_CONFIG_SOURCE_DIR`). A cada início, o entrypoint copia os arquivos desse diretório (também `broker.xml` e outros, se houver) para `CLUSTER_CONFIG_DIR`, que precisa ser gravável, porque o GeoServer reescreve o arquivo. Sem nada montado, a imagem cria em `CLUSTER_CONFIG_DIR`, se ainda não existir, um `cluster.properties` com o cluster desligado. As antigas variáveis `CLUSTER_CONFIG_*` (por exemplo `CLUSTER_CONFIG_TOGGLE_MASTER`) não são mais lidas: o log avisa que foram ignoradas.

Exemplos prontos em [`conf/cluster/master`](conf/cluster/master/cluster.properties) e [`conf/cluster/slave`](conf/cluster/slave/cluster.properties) (broker em `tcp://activemq:61616`):

```bash
docker run -d --name gs-master --hostname gs-master \
  -v ./conf/cluster/master:/etc/geoserver/cluster:ro ndscprm/geoserver:2.28.6-java17
docker run -d --name gs-slave-0 --hostname gs-slave-0 \
  -v ./conf/cluster/slave:/etc/geoserver/cluster:ro ndscprm/geoserver:2.28.6-java17
```

O master e os slaves precisam ver o mesmo diretório de dados (ou o slave recebe uma cópia do master ao subir), e o broker precisa estar no ar antes dos nós.

* **`instanceName` é o nome da fila do nó no broker** (`Consumer.<instanceName>.VirtualTopic.geoserver`). Sem a chave no arquivo montado, o entrypoint usa o hostname do container (no Kubernetes, o nome do pod: estável nos slaves de um StatefulSet). Assim, um slave reiniciado volta para a mesma fila e consome o que chegou enquanto estava fora, em vez de deixar uma fila sem consumidor acumulando mensagens no broker (o que acontecia quando a extensão sorteava um UUID a cada início). No `docker run`/compose, fixe o `--hostname`/`hostname:` de cada nó.
* Nunca repita o `instanceName` em dois nós: eles dividem a fila, e cada mensagem chega a um só. Por isso, não ponha a chave num arquivo usado por várias réplicas.
* Um nó removido de vez (por exemplo, réplica a menos no StatefulSet) deixa a fila dele no broker acumulando mensagens até voltar. Se não for voltar, apague a fila pelo console do ActiveMQ.

Limitações conhecidas:

* **Workspace, namespace e datastore padrão não são replicados no Java 17 e 21.** A extensão tenta serializar o catálogo inteiro, e o Java recusa: o log do master mostra `No converter available` (`ReentrantLock` ou `AccessControlContext`). `--add-opens` só muda o erro de pacote, e o GeoServer 2.28 exige Java 17 ou mais novo. Os demais itens do catálogo (workspaces, stores, camadas, estilos) replicam. Depois de trocar um padrão no master, reinicie os slaves com o diretório de dados do master.
* Arquivos de dados não passam pelo JMS: cada nó precisa do arquivo no mesmo caminho (volume compartilhado) ou de um banco.
* Não recarregue o catálogo do master (`/rest/reload`) nem altere a configuração pelos slaves.

## Fontes extras

Monte os arquivos de fontes em `/usr/local/share/fonts`, ou crie uma imagem derivada:

```dockerfile
FROM ndscprm/geoserver:2.28.6-java17
COPY fonts /usr/share/fonts/sgb
```

## Build

```bash
docker build --build-arg JAVA_MAJOR_VERSION=17 --build-arg GEOSERVER_VERSION=2.28.6 -t geoserver:local .
.github/scripts/smoke-test.sh geoserver:local
```

| Build arg | Padrão |
| --- | --- |
| `JAVA_MAJOR_VERSION` | `11` |
| `GEOSERVER_VERSION` | ver o `Dockerfile` |
| `GEOSERVER_EXTENSIONS` | `oracle,sqlserver,app-schema,importer,jms-cluster,backup-restore,control-flow,elasticsearch,wps,wps-download,feature-pregeneralized` (perfis do WAR da 2.27 em diante; até a 2.26, o CI acrescenta `excel`) |
| `GEOSERVER_PLUGIN_MODULES` | `extension/excel-core,extension/excel-wfs` (formato de saída Excel do WFS, 2.27 em diante; vazio até a 2.26) |
| `GEOSERVER_DATA_DIR` | `/srv/geoserver/data` |
| `MAVEN_IMAGE_TAG`, `TOMCAT_IMAGE_TAG`, `MAVEN_OPTS`, `GEOSERVER_GIT_URL` | ver o `Dockerfile` |

Cada item de `GEOSERVER_EXTENSIONS` precisa ser um perfil do `web/app/pom.xml` da versão construída, e cada item de `GEOSERVER_PLUGIN_MODULES` um módulo dela (caminho sob `src/`); um nome que não existe interrompe o build. `GEOSERVER_PLUGIN_MODULES` serve para o que o GeoServer distribui como plugin, sem perfil no WAR: cada módulo é compilado, e o jar dele, com as dependências que o WAR ainda não tem, vai para o `WEB-INF/lib` (o `install.log` do WAR registra o que entrou e o que já existia).

O formato de saída Excel do WFS era o perfil `excel` até a 2.26; a partir da 2.27 o GeoServer o dividiu em `excel-core` e `excel-wfs`, sem perfil no WAR, que são o padrão de `GEOSERVER_PLUGIN_MODULES`. Para construir uma versão até a 2.26 com Excel:

```bash
docker build --build-arg JAVA_MAJOR_VERSION=11 --build-arg GEOSERVER_VERSION=2.26.4 \
    --build-arg GEOSERVER_EXTENSIONS=oracle,sqlserver,excel,app-schema,importer,jms-cluster,backup-restore,control-flow,elasticsearch,wps,wps-download,feature-pregeneralized \
    --build-arg GEOSERVER_PLUGIN_MODULES= \
    -t geoserver:2.26.4 .
```

O teste de fumaça (`.github/scripts/smoke-test.sh`) roda no CI antes da publicação: usuário da imagem, formato de saída `excel2007` no WFS, UID arbitrário com filesystem somente leitura, `user.name`/`user.home` da JVM (nss_wrapper), outro contexto, CORS, CSRF (lista, host do `PROXY_BASE_URL`, valores inválidos), cookie `SameSite=Lax`, contexto na raiz e valores inválidos de `GEOSERVER_CONTEXT_PATH`, `GEOWEBCACHE_CACHE_DIR` criado e valores inválidos, `GEOSERVER_CONSOLE_DISABLED` sem diferença de maiúsculas, `GEOSERVER_APPSCHEMA_PROPERTIES_FILE` (arquivo, ausente, diretório, relativo), opções da JVM (heap pelo limite de memória, padrões mantidos com as variáveis do usuário, outro coletor), regras de acesso no diretório de dados vazio, `cluster.properties` montado (o aviso das variáveis `CLUSTER_CONFIG_*` e o `instanceName` pelo hostname), reinício, permissões do diretório de dados e a mensagem sem o volume em `conf/Catalina`.
