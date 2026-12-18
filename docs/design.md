# tjit — Design

> Status: fases 1 e 2 implementadas (2026-12-01); ver §14 e §15. Nome do pacote
> provisório: `tjit`. Comando principal: `tjit::proc`.

## 1. Objetivo

Permitir que **código Tcl puro**, escrito num subconjunto controlado da
linguagem, seja traduzido para C e compilado em memória pelo
[jitc](../../jitc) (libslimcc + MIR) em tempo de execução, para que
caminhos quentes, como parsers, tokenizadores, laços numéricos e
validadores, rodem perto da velocidade de C sem que o programador escreva C.

O princípio central: **todo `tjit::proc` é também uma `proc` Tcl válida**.
Se o jitc não estiver disponível, ou se a compilação falhar num modo
permissivo, o mesmo código roda interpretado e dá o mesmo resultado.

### Não-objetivos

- Não é um JIT transparente para qualquer Tcl. Só o código marcado com
  `tjit::proc` é compilado.
- Não substitui o interpretador nem exige mudanças no core do Tcl.
- Não suporta `upvar`/`uplevel` *para dentro* de um `tjit::proc`, nem `yield`
  de dentro de código compilado (ver §8).

### Por que especializar tipos (resultado do estudo)

O protótipo em `research/poc` (ver `docs/estudo.md`) mostrou que:

| benchmark | interpretado | C "boxed" (só tira o dispatch) | C "unboxed" (tipos especializados) |
|---|---|---|---|
| laço numérico `f 1e6` | 1,0× | 0,5× | ~190× |
| `fib 25` recursivo | 1,0× | 1,4× | ~165× |

Eliminar só o loop de dispatch não ganha nada. O ganho vem de manter os
valores fora de `Tcl_Obj` (inteiros, codepoints, ponteiros) e de fazer
chamadas diretas entre funções. Por isso o design gira em torno de tipos.

## 2. Sintaxe

Duas sintaxes **equivalentes**, normalizadas para a mesma estrutura interna
por `lib/signature.tcl`. O custo de suportar as duas é um único parser de
~100 linhas, com testes em `tests/signature.test`.

### 2.1 Dicas na assinatura

```tcl
tjit::proc count_digits {s:string {from:int 0}} int {
    set n 0
    set len [string length $s]
    for {set i $from} {$i < $len} {incr i} {
        if {[string is digit [string index $s $i]]} { incr n }
    }
    return $n
}
```

### 2.2 Opção `-types` (lista de argumentos 100% Tcl padrão)

```tcl
tjit::proc count_digits {s {from 0}} {
    ...
} -types {s string from int -> int}
```

### 2.3 Regras

- Forma geral: `tjit::proc name arglist ?rettype? body ?options?`.
- O `rettype` está presente se e somente se a palavra depois dele (o corpo)
  não começa com `-`. Como as opções sempre começam com `-`, não há
  ambiguidade.
- Dica na assinatura: `nome:tipo`, com **um** dois-pontos. `::` é sintaxe de
  namespace e é rejeitado. Valor padrão: `{n:int 0}`.
- As formas podem ser **misturadas**. Um mesmo parâmetro, ou o retorno, só
  pode receber tipos diferentes uma vez; se repetir o mesmo tipo, tudo bem.
- Parâmetro sem tipo vira `obj`, e retorno sem tipo também.
- `args` é sempre `list` e tem de ser o último parâmetro.
- O valor padrão é verificado contra o tipo (`{n:int abc}` dá erro).
- Para a `proc` interpretada de fallback, as dicas são removidas
  (`procArgs`). Isso é necessário porque `s:string` é um nome de variável
  Tcl válido e, sem a remoção, `$s` não existiria.

### 2.4 Opções

| opção | efeito |
|---|---|
| `-types spec` | tipos no formato `{p1 t1 p2 t2 ... ?-> ret?}` |
| `-inline` | força o inline nos pontos de chamada (§7) |
| `-noinline` | proíbe o inline |
| `-strict` | qualquer saída para o Tcl (§6.2) vira erro de compilação |
| `-module nome` | módulo de compilação (§5.1); o padrão é o namespace da proc |

## 3. Sistema de tipos

| tipo | representação em C | fronteira Tcl → C | fronteira C → Tcl |
|---|---|---|---|
| `int` | `int64_t` | `Tcl_GetWideIntFromObj` | `Tcl_NewWideIntObj` |
| `double` | `double` | `Tcl_GetDoubleFromObj` | `Tcl_NewDoubleObj` |
| `bool` | `int` (0/1) | `Tcl_GetBooleanFromObj` | `Tcl_NewBooleanObj` |
| `char` | `int32_t` (codepoint) | string de 1 caractere | `Tcl_NewUnicodeObj` |
| `string` | `{const Tcl_UniChar *p; Tcl_Size len; Tcl_Obj *o}` | `Tcl_GetUnicodeFromObj` (uma vez) | o `Tcl_Obj` original, ou um novo para substrings |
| `bytes` | `{const unsigned char *p; Tcl_Size len; Tcl_Obj *o}` | `Tcl_GetBytesFromObj` | `Tcl_NewByteArrayObj` |
| `list` | `Tcl_Obj*` (boxed; `Tcl_ListObjGetElements` em laços) | — | — |
| `dict` | `Tcl_Obj*` (boxed) | — | — |
| `obj` | `Tcl_Obj*` (sem especialização) | — | — |
| `void` | (só retorno) | — | resultado vazio |

- **Variáveis locais**: o tipo é **inferido** a partir de literais, operações
  e tipos dos parâmetros (SSA + propagação, à moda de
  `tclquadcode/quadcode/typecheck.tcl`). Se a inferência não chega a um
  tipo único, a variável vira `obj`. Não há dica de tipo para locais na v1;
  isso fica como questão em aberto (§12).
- **Inteiros**: 64 bits. Em caso de overflow, **erro**
  (`TJIT OVERFLOW`), sem promoção a bignum. Isso diverge
  conscientemente do Tcl e fica documentado.
- **Strings**: no Tcl 9, `string index` é O(1) sobre a representação
  Unicode. Convertendo uma vez na entrada, `string index $s $i` vira
  `s.p[i]` e `string length` vira `s.len`.
- **Regra de ouro**: o laço quente tem que ficar inteiro dentro do código
  compilado. Conversões nas fronteiras custam caro e devem ocorrer uma vez
  por chamada, não por iteração.
- **Guardas de entrada**: se um argumento não converte para o tipo
  declarado, o comportamento padrão é **erro com a mensagem do Tcl**.
  Como alternativa (opção futura `-fallback`), pode-se chamar a versão
  interpretada.

## 4. Subconjunto suportado (v1)

**Dentro**

- `set`, `incr`, `append` e `lappend` em variáveis locais escalares;
- `expr` com operadores aritméticos, de comparação, lógicos e bit a bit, e
  as funções matemáticas comuns;
- `if`, `while`, `for`, `foreach` (sobre `list` e, via `tjit::chars`, sobre
  `string`), `switch` com padrões literais (`-exact`), `break`, `continue`,
  `return`, `error`, `throw` e `try` simples;
- `string index|range|length|first|last|equal|compare|is <classe>|map`
  (com mapa constante), `string cat`;
- `list`, `lindex`, `llength`, `lrange`, `lappend`, `lset` em locais;
  `dict get|set|exists` (boxed);
- chamadas a outros `tjit::proc` (direta, §6.1) e a comandos Tcl quaisquer
  (saída, §6.2).

**Fora (erro de compilação com mensagem clara)**

- `upvar`, `uplevel`, `global`, `variable`, `namespace upvar` — na v1, o
  acesso a estado fora da proc se faz por parâmetros e retorno;
- `eval`, `subst`, `uplevel`, `info level/frame/locals`, `trace`;
- `yield`, `yieldto`, `coroutine`;
- arrays Tcl (`a(x)`).

## 5. Arquitetura e pipeline

```
tjit::proc ──► signature::parse ──► cria proc interpretada (fallback, sempre)
                     │
                     ▼ (na 1ª chamada, ou em tjit::compile)
         getbytecode da proc de fallback
                     │
                     ▼
      front-end: bytecode ──► IR (blocos básicos, SSA)
                     │         camada isolada por versão do Tcl (9.0 / 9.1)
                     ▼
      verificação do subconjunto ── falha ──► erro (ou fallback interpretado)
                     │
                     ▼
      inferência de tipos, inline nível B (futuro), constfold, DCE
                     │
                     ▼
      geração de C por MÓDULO (uma cdef) + runtime (static inline)
                     │
                     ▼
      jitc: compila (cache no valor da cdef), bind das portas Tcl
```

**Front-end via bytecode.** O compilador do Tcl já resolve `expr`, `if`,
`for`, `foreach`, `switch`, `incr` e os subcomandos de `string` e `list` em
opcodes. O que sobra como `invokeStk` é chamada a comando. O risco é que
`getbytecode` é API "unsupported" e os opcodes mudam entre 8.6, 9.0 e 9.1.
Por isso a tradução opcode → IR fica isolada (`lib/frontend/tcl90.tcl`,
`tcl91.tcl`, …). Se ficar frágil demais, um parser de fonte próprio pode
substituí-la sem mexer no resto.

**Compilação preguiçosa.** `tjit::proc` cria a proc interpretada na hora e
registra um stub. A primeira chamada compila o **módulo inteiro** e troca o
stub pela porta compilada. `tjit::compile ?módulo?` força a compilação
antecipada.

### 5.1 Módulos

- Um módulo é o conjunto de `tjit::proc` que vira **uma cdef**. O padrão é o
  namespace; `-module` muda isso.
- Motivo: o MIR só faz inline dentro da mesma cdef, e chamadas entre cdefs
  diferentes (`use`/`symbols`) nunca recebem inline (README do jitc).
- Redefinir uma proc do módulo invalida o módulo, que é recompilado na
  próxima chamada. O jitc guarda o compilado pelo valor da cdef, então
  voltar a um conjunto já visto é barato.

### 5.2 Duas portas por função

Cada `tjit::proc foo` gera:

1. **Porta tipada (C)**: `static RT_ret foo__t(RT_ctx *ctx, int64_t a, RT_str s)`,
   usada por outros `tjit::proc` do módulo, sem `Tcl_Obj` e sem lookup.
2. **Porta Tcl**: um `Tcl_ObjCmdProc` que confere `objc`, aplica padrões,
   converte os argumentos conforme os tipos, chama a porta tipada e converte
   o retorno. É o que o Tcl comum chama.

Erros dentro da porta tipada propagam por código de retorno, com a mensagem
e o `-errorcode` montados no `interp` via `ctx`.

## 6. Interação com outras procs

### 6.1 `tjit::proc` → `tjit::proc`: chamada direta

- Dentro do mesmo módulo, é uma chamada C para a porta tipada.
- De módulos diferentes, passa por `jitc` `use`/`symbols`, ainda direta,
  mas sem inline.
- **Vinculação na compilação e invalidação por evento**: o pacote coloca
  `trace add command {rename delete}` em cada `tjit::proc` e intercepta a
  redefinição via `tjit::proc`/`proc`. Qualquer mudança invalida os
  módulos dependentes, que são recompilados na próxima chamada. Não há
  guarda por chamada.
- Diferença observável em relação ao Tcl: uma execução já em andamento
  termina com a versão antiga.

### 6.2 `tjit::proc` → comando Tcl comum: saída

- Via `Tcl_EvalObjv`. Os argumentos são encaixotados (`Tcl_Obj`) e o
  resultado é convertido para o tipo esperado pelo contexto (ou fica `obj`).
- É correto, mas custa uma chamada Tcl completa. Serve para coisas fora do
  caminho quente.
- `-strict` transforma saídas em erro de compilação, e o compilador emite
  um aviso listando cada saída (com linha) mesmo sem `-strict`.
- Limitações:
  - o comando chamado **não enxerga** as variáveis do `tjit::proc`, então
    `upvar 1`/`uplevel 1` lá dentro apontam para o frame de quem chamou o
    `tjit::proc`. Isso fica documentado. Futuramente, um `CallFrame` mínimo
    pode ser empilhado quando houver saídas;
  - `yield` dentro do comando chamado falha com "cannot yield: C stack
    busy".
- Comandos internos mapeados (`string`, `list`, `dict`… do §4) **não** são
  saídas, porque viram C direto.

### 6.3 Tcl comum → `tjit::proc`

É um comando como outro qualquer, pela porta Tcl (§5.2).

### 6.4 Futuro: promoção automática

Quando um `tjit::proc` chama uma `proc` comum cujo corpo cabe no subconjunto,
o compilador pode compilá-la também, com tipos inferidos no ponto de
chamada e a mesma invalidação. Isso fica atrás de uma opção (`-promote`),
porque muda o comportamento de procs que não foram marcadas.

## 7. Inline

**Nível A (v1): delegar ao MIR.**

- `-inline` emite a porta tipada como `static inline`. O MIR faz inline de
  até ~200 instruções para funções `inline` e ~50 para as demais, dentro da
  mesma cdef.
- Sem dica, o compilador emite `static inline` para funções-folha pequenas.
- `-noinline` emite `__attribute__((noinline))`, se o slimcc respeitar; se
  não, uma função não-`inline` comum.

**Nível B (futuro): inline no IR.**

- Substituir o corpo da função chamada no ponto de chamada, antes de gerar
  C. Permite especializar pelos tipos e constantes daquele ponto: constfold
  através da fronteira, e uma versão por combinação de tipos para funções
  sem dicas.
- Referência: `tclquadcode/quadcode/inline.tcl`.

**Regras**

- Recursão (direta ou mútua) não recebe inline.
- Inline cria dependência. Redefinir a função invalida quem a chama, pelo
  mesmo mecanismo do §6.1.

## 8. Erros, depuração e testes

- **Mensagens de erro** iguais às do Tcl sempre que possível, com
  `-errorcode` e `-errorinfo` contendo o nome da proc e a linha no fonte
  Tcl.
- **`#line`**: o C gerado traz `#line N "proc:nome"`. Com `jitc -g -O2`, o
  gdb mostra a linha **Tcl**.
- **`tjit::dump c|ir|mir nome`** mostra cada estágio (o MIR vem via
  `jitc::dump mir`).
- **Teste diferencial**: o modo `tjit::configure -verify 1` roda as duas
  versões, compilada e interpretada, e compara resultado e erro. É o
  principal mecanismo contra divergência semântica.
- **Relatório de compilação**: `tjit::report nome` lista os tipos inferidos,
  as saídas para o Tcl e as decisões de inline.

## 9. Runtime em C

Um cabeçalho (`lib/runtime.h`) com helpers `static inline` (o MIR faz
inline):

- conversões de fronteira, `RT_str`/`RT_bytes`, `string index`/`range`,
  classes de caractere (`string is digit/alpha/space/...` como tabelas);
- aritmética com verificação de overflow (`__builtin_*_overflow`, se o
  slimcc suportar; senão, verificações explícitas);
- construção de erros no `interp` (`RT_error(ctx, code, fmt, ...)`);
- **regras de geração validadas no MIR** (detalhes em `estudo.md`): nunca
  `__builtin_*_overflow` (~70–100× mais lento no slimcc/MIR), sempre
  variáveis escalares em vez de arrays, sempre `Tcl_WideInt`/`Tcl_WideUInt`;
  análise de intervalos para eliminar verificações de overflow;
- só API pública do Tcl (stubs). Os ganhos vêm de *não* chamar o Tcl no
  laço quente, então não é preciso acesso ao `tclInt.h`.

## 10. Empacotamento

- Pacote `tjit`, escrito em Tcl, mais o backend nativo `libjtmir`
  (`native/`, §19). O jitc (`>= 0.9`) é um backend opcional, usado só pela
  API pública dele (`symbols`, `bind`, `dump`).
- Estrutura:
  ```
  tjit/
    lib/        signature.tcl, frontend/, ir/, types/, codegen/, runtime.h, tjit.tcl
    tests/      *.test (tcltest), incluindo testes diferenciais
    bench/      comparações com interpretado, rl_json, jitclib::json_check
    docs/       design.md, estudo.md
    research/   poc/ (protótipo bytecode → C do estudo)
  ```

## 11. Riscos

| risco | mitigação |
|---|---|
| divergência semântica em casos de borda (Unicode, formatação de double, overflow) | teste diferencial (§8), documentar as divergências deliberadas |
| opcodes mudam entre versões do Tcl | front-end isolado por versão, testes por versão |
| o usuário cai em saídas para o Tcl e não ganha nada | avisos de compilação, `-strict`, `tjit::report` |
| tempo de compilação (5–30 ms por cdef, medido) em procs pouco usadas | compilação preguiçosa e por módulo; o cache do jitc evita repetir |
| jitc só suporta Linux x86_64/aarch64 | fallback interpretado automático em outras plataformas |

## 12. Roadmap

1. **Fundação** ✅ (§14): `signature.tcl`, front-end 9.0, verificador do
   subconjunto, inferência de tipos para `int`/`bool`/`double`, codegen +
   jitc, portas Tcl e tipadas, chamadas diretas dentro do módulo.
2. **Strings e listas** ✅ (§15): `string`/`char`/`list`, `string is`,
   `switch`, `foreach`, `lappend`/`append`, `error`. **Fatia vertical**:
   tokenizador JSON em Tcl puro, medido contra o interpretado e contra
   `jitclib::json_check` (re2c em C). `bytes` e `dict` ficaram para depois.
3. **Módulos e chamadas** ✅ (§16, §17 variáveis do Tcl): saídas para o Tcl, chamadas entre
   módulos, invalidação por trace, `-strict`, `tjit::report`. Inline nível
   A e chamadas diretas em C entre módulos ficaram para depois.
4. **Ferramentas**: `#line`/`-g`, `tjit::dump`, `tjit::report`, modo
   `-verify`.
5. **Avançado**: `list`/`dict` com elementos tipados, inline nível B (o nível A está no §28),
   promoção automática, `CallFrame` mínimo para saídas.
6. **Backend próprio** ✅ (§19): libjtmir sobre o MIR oficial; jitc opcional.
7. **Documentação para usuários, em inglês** ✅ (`docs/book`, README): o README passa para inglês
   e a documentação vira um livro no estilo mdBook, publicado no GitHub
   Pages, com exemplos executáveis para cada recurso:
   instalação, assinaturas e tipos, o que compila em C × o que sai para o
   Tcl (com `tjit::report`), módulos e invalidação (inclusive a
   consequência de trocar um `tjit::proc` por `proc`, §16), diferenças em
   relação ao Tcl, mensagens de erro e como corrigi-las, e benchmarks.
8. **Compilação em camadas** (§59): caminhos frios em funções
   separadas ✅, subida de camada por contador ✅ (`-tierup`), compilação
   em segundo plano ✅ (`-background`) e, por último, especulação guiada
   por perfil.

## 13. Questões em aberto

- Dicas de tipo para **variáveis locais** (`tjit::type i int`?) ou só
  inferência?
- Tipos parametrizados (`list<int>`, `dict<string,int>`) valem a
  complexidade?
- O padrão para falha de guarda de entrada deve ser erro ou fallback
  interpretado?
- Overflow de `int`: erro (proposta atual) ou fallback para a versão
  interpretada com bignum?

## 14. Fase 1 — o que foi implementado

### Arquivos

| arquivo | papel |
|---|---|
| `lib/tjit.tcl` | pacote: `tjit::proc`, `tjit::compile`, `tjit::dump c\|types`, `tjit::configure`; registro de módulos, stubs de compilação preguiçosa |
| `lib/signature.tcl` | as duas sintaxes de dicas (§2) |
| `lib/frontend.tcl` | `getbytecode lambda` (compila no namespace certo, sem procs auxiliares), normalização de opcodes, mapa pc → linha/comando |
| `lib/analyze.tcl` | interpretação abstrata do bytecode: tipos das variáveis, da pilha e dos retornos; ponto fixo no módulo para inferir retornos de procs recursivas e mutuamente recursivas; verificação do subconjunto com mensagens com linha |
| `lib/codegen.tcl` | C por módulo: porta tipada + `Tcl_ObjCmdProc`; slots da pilha como variáveis escalares por profundidade/tipo; peephole de `/` e `%` por potência de 2 |
| `lib/runtime.h` | aritmética verificada em macros (sem ponteiros, sem `__builtin_*_overflow`), semântica de `/`, `%`, `**`, shifts e comparação exata int×double, mensagens de erro do Tcl |
| `tests/compile.test` | 46 testes, a maioria **diferencial** (compilado × interpretado, comparando resultado, erro e `-errorcode`) |
| `bench/numeric.tcl` | benchmark da fase |

### Subconjunto da fase 1

- Parâmetros `int`, `double` e `bool` (todos tipados), com valores padrão;
  retorno `int`, `double`, `bool` ou `void`. **Sem tipo de retorno
  declarado, ele é inferido**, inclusive em recursão.
- Variáveis locais escalares com tipo inferido (um tipo por variável).
- `set`, `incr` (inclusive criando a variável), `expr` com todos os
  operadores aritméticos, bit a bit, de comparação e lógicos, `?:`, as
  funções `double int entier wide round bool abs min max sqrt exp log log10
  sin cos tan asin acos atan sinh cosh tanh floor ceil pow atan2 fmod hypot`.
- `if`/`elseif`/`else`, `while`, `for`, `break`, `continue`, `return`.
- Chamadas a `tjit::proc` do mesmo módulo (C direto, com limite de
  profundidade).

### Resultados (`bench/numeric.tcl`, Ryzen 7 3700U, Tcl 9.0.2, jitc 0.9 -O2)

| bench | interpretado | jit | ganho |
|---|---|---|---|
| sumsq 1e6 | 137 ms | 2,0 ms | 69× |
| fib 25 | 82 ms | 1,35 ms | 60× |
| collatz 1e5 | 2246 ms | 33 ms | 68× |
| gcdsum 300 | 55 ms | 2,2 ms | 25× (divisão por variável: `idiv` em hardware) |
| mandel 200² (double) | 1893 ms | 22 ms | 86× |

Compilar o módulo com as 5 procs (análise em Tcl + codegen + MIR) leva
~45 ms.

### Decisões tomadas na implementação

- **Parâmetro sem tipo é erro** na fase 1. O tipo `obj` chega com as
  saídas para o Tcl (fase 3).
- **Retorno sem tipo é inferido**, e não tratado como `obj`.
- **Overflow de 64 bits é erro** `TJIT OVERFLOW`. Os testes
  diferenciais aceitam exatamente essa divergência: o jit dá esse erro
  quando o Tcl produziria um bignum.
- **Parâmetros tipados são normalizados na entrada**: `x:double` chamado
  com `3` vale `3.0`, e `return $x` devolve `3.0`. O Tcl devolveria `3`.
- **Variável possivelmente não definida é erro de compilação**. O Tcl só
  falharia em tempo de execução.
- **Limite de recursão** entre `tjit::proc`s: 10000. O padrão do Tcl é
  1000, então o jit aceita mais.

### Limitações conhecidas (para as próximas fases)

- ~~`rename`/`proc` por cima de um `tjit::proc` não invalidam os
  dependentes~~: resolvido na fase 3 (traces de comando, §16).
- Laços compilados não checam `interp cancel`/limits: um laço infinito não
  pode ser interrompido. Planejado: checagem barata em back-edges (fase 4).
- `errorInfo` não ganha os quadros "(procedure ... line N)" do código
  compilado (fase 4).
- O front-end só foi validado no Tcl 9.0; o 9.1 é recusado com mensagem
  clara até ganhar sua tabela de opcodes.

## 15. Fase 2 — strings, chars e listas

### Modelo de valores

- **`char`**: um codepoint em `Tcl_WideInt`, com `-1` representando `""`
  (o `string index` fora do intervalo). É o tipo de `string index`.
  Comparações de char com char ou com constantes de até 1 caractere viram
  comparações de inteiros. Para um caractere só, a ordem numérica do Tcl e
  a de codepoint coincidem, inclusive para dígitos.
- **`obj`**: um `Tcl_Obj*`. Cobre `string`, `list` e `dict` da assinatura,
  porque em Tcl uma lista *é* uma string. Variáveis podem misturar `char`
  e `obj` (vira `obj`, com boxing do char), mas nunca números com strings.
- **Constantes** guardam o texto original. Ao virar string, `0x10`
  continua `0x10`.

### Contagem de referências

- Variáveis e slots **próprios** da pilha têm exatamente uma referência,
  ou `NULL`. Toda saída, normal ou de erro, passa por uma limpeza única
  (`Q_ok`/`E_out`).
- Carregar uma variável `obj` na pilha é **emprestado**: não gera código
  nem refcount, o valor é um alias da variável (atributo `src`). O mesmo
  vale para literais (`jt_lit[]`). Isso mantém `lappend toks …` sem cópia:
  o objeto continua não compartilhado.
- O empréstimo vira referência própria ("materialização") em dois casos:
  quando a variável vai mudar enquanto o alias ainda está na pilha, ou numa
  aresta para um ponto de junção onde o valor é próprio. As duas decisões
  vêm da análise; o gerador só compara o estado de entrada com o de saída
  de cada instrução e de cada aresta.

### Cache de Unicode

- Uma variável usada em `string index/length/range/is/first` ganha
  `vNu`/`vNn` (o ponteiro e o tamanho). Assim, `string index $s $i` vira
  `vNu[i]`, com teste de limites.
- O cache é atualizado depois de cada store na variável. Depois de uma
  operação que pode alterar a representação interna de um objeto (lista,
  conversão numérica ou booleana, chamada), ele só é atualizado para as
  variáveis cujo objeto **é** um dos operandos, com uma comparação de
  ponteiro em tempo de execução.
- Constantes viram arrays `static const Tcl_UniChar` no C. Medido: no Tcl
  9.0.2, `Tcl_GetUnicodeFromObj` custa microssegundos por chamada mesmo
  com a representação pronta. Chamá-lo de forma conservadora após cada
  `lappend` era o principal custo, até isso ser corrigido.

### Operações suportadas

- **Strings**: `string length/index/range` (índices inteiros, `end`,
  `end-N`), `eq`/`ne`, `string compare/equal`, `<`/`>` contra constante
  não numérica, `string is` com as classes de caractere,
  `string first/last` (2 argumentos), `string match ?-nocase?`,
  `tolower/toupper/totitle`, concatenação (`"a$x[...]"`), `append`.
- **Listas**: `list`, `llength`, `lindex`, `lrange` (índices constantes),
  `lappend`, `in`/`ni`, `foreach` (N variáveis, N listas, `break` e
  `continue`).
- **`switch`** compilado pelo Tcl (`jumpTable`): vira `switch` de C sobre
  codepoints quando o valor é char.
- **Erros**: `error msg ?info? ?code?` e `return -code error ?-errorcode …?`.
- **Conversões**: `int()`/`double()` de strings, `incr` com quantidade ou
  variável string, string como condição (`if {$s}`), todos com as
  mensagens do Tcl.
- **Assinatura**: parâmetros `char`, `string` e `list`, com valores padrão;
  retorno `char`, `string` ou `list`.

### Peepholes

- `string first $char "constante"` vira um `switch` de C com o índice
  resolvido em tempo de compilação.
- `$x in {a b c}` com lista constante vira comparações contra os
  elementos.

### Resultados (`bench/json.tcl`, documento JSON de 1 MB, Ryzen 7 3700U)

| | interpretado | tjit::proc | ganho |
|---|---|---|---|
| tokenizar (304 mil tokens numa lista) | 538 ms | 62 ms | 8,6× |
| contar tokens (só varredura) | 455 ms | 11 ms | 41× |
| `jitclib::json_check` (re2c em C, referência) | — | 2,5 ms | tjit::proc 4,5× mais lento que C escrito à mão |

O perfil do `tokenize` compilado mostra que o custo está na alocação de
`Tcl_Obj` e no crescimento da lista (alocador do Tcl, dados por thread).
O código gerado aparece na faixa de 1%. É o custo inerente de produzir
objetos Tcl, que o interpretador também paga.

### Ferramenta: lint com gcc

`JT_LINT=1 tclsh9.0 tests/….test` compila cada módulo gerado com
`gcc -Wall -Wextra`. Foi assim que se achou uma captura de variável em
macro (`_n` do `JT_OSET` sombreando o `_n` do código gerado) que o
slimcc/MIR aceitava em silêncio. As macros de `runtime.h` agora usam o
prefixo `_jt_`.

### Limitações conhecidas

- **`switch` com padrões escapados não é compilado pelo Tcl**: `"\t"`,
  `"\{"`, `"\""`, `"\\"`, nem na forma de palavras separadas. O erro
  sugere `if/elseif` com `eq`, que gera comparações de codepoint
  equivalentes. As formas `{"}`, `{[}`, `:` e `,` funcionam.
- **Thread**: as tabelas de literais e de chars de um módulo (`jt_lit`,
  `jt_chr`) são `Tcl_Obj` estáticos. Um módulo compilado só pode ser usado
  pela thread que o criou.
- **Fora desta fase**: `dict`, `string map/trim/repeat`, `string is
  integer`, `lset`, `concat`, `join`/`split`, `string first` com índice
  inicial, `bytes`. Na fase 3 (§16) quase todos passaram a funcionar,
  por saída ou por fallback de opcode, mas ainda sem C próprio.

## 16. Fase 3 — saídas para o Tcl e módulos

### Resolução de comandos (`invokeStk`)

Cada chamada que o Tcl não compilou em bytecode é classificada em tempo de
compilação:

| tipo       | quando                                   | como                                   |
|------------|------------------------------------------|----------------------------------------|
| `mathfunc` | `tcl::mathfunc::NOME`                     | C inline                               |
| `call`     | `tjit::proc` do mesmo módulo               | chamada C à porta tipada               |
| `xcall`    | `tjit::proc` de outro módulo               | pelo comando Tcl, resultado convertido para o tipo declarado do alvo |
| `escape`   | qualquer outro comando, ou nome calculado | `Tcl_EvalObjv`, resultado `obj`        |

- **Saída** (`jt_escape`): o vetor é `{::apply {args {{*}$args} NS} cmd
  arg…}`. O comando resolve como resolveria dentro do namespace do
  `tjit::proc`, e roda abaixo de um quadro de proc descartável: `upvar 1`
  e `uplevel 1` no chamado caem nesse quadro, nunca no de quem chamou o
  `tjit::proc`. O lambda é um literal do módulo, então o bytecode dele é
  compilado uma vez só.
- Argumentos numéricos e chars são encaixotados (`Tcl_Obj` temporário). Os
  objetos são passados emprestados, sem cópia.
- O resultado de uma saída é `obj`. Para usá-lo como número é preciso
  converter (`int()`/`double()`), como qualquer string. Exceção: `xcall`
  já converte para o tipo de retorno declarado do `tjit::proc` chamado.
- `break`/`continue` vindos do comando chamado viram erro (o `apply`
  produz `invoked "break" outside of a loop`). Outros códigos não-OK viram
  erro `TJIT RETURNCODE`.
- **Parâmetros sem tipo** são aceitos e valem `string`.
- **`args`** (último parâmetro, sempre `list`): a porta Tcl monta a lista
  com as palavras restantes (`Tcl_NewListObj` sobre `objv`), e a mensagem
  de `wrong # args` sai igual à do Tcl (`?arg ...?`). Numa chamada direta
  no mesmo módulo, as palavras extras viram uma lista montada no ponto de
  chamada, e a chamada continua sendo C direto. Pela porta Tcl (`xcall`)
  as palavras vão como estão.

### Comandos que precisam do quadro de quem chama

Um `tjit::proc` não tem quadro Tcl: as variáveis vivem em C. Por isso são
rejeitados na compilação, com mensagem que sugere a forma de valor:
`set/unset/incr/append/lappend/lassign/lset/upvar/uplevel/global/variable/
eval/catch/try/…` chamados como saída, `dict` com variável (`dict set`,
`dict with`…), `regexp` com variáveis de captura (use `-inline`),
`regsub` com variável, `scan` com variáveis, `gets chan var`, `binary
scan`, `info exists/locals/vars/level/frame/…` e `namespace upvar`.

O Tcl 9 compila subcomandos de ensemble direto para a implementação
(`info vars` chega como `::tcl::info::vars` sem o subcomando). A checagem
reconstrói o par comando/subcomando antes de decidir.

### Fallback de opcodes

O Tcl compila vários comandos em opcodes próprios em vez de `invokeStk`
(`string map {a b} $s` vira `strmap`). Opcodes sem tradução para C que só
calculam um valor a partir dos operandos (sem variáveis e sem desvio)
viram uma chamada ao comando Tcl equivalente (tipo `builtin`, chamado
direto, sem o `apply`):

| opcode | comando |
|---|---|
| `strmap` | `string map [list A B] S` (helper `::tjit::rt::strmap`) |
| `strtrim`, `strtrimLeft`, `strtrimRight` | `::tcl::string::trim…` |
| `strreplace` | `::tcl::string::replace` |
| `concatStk N` | `::concat` |
| `listConcat` (`list {*}$l x`) | `::tjit::rt::listConcat` |
| `lindexMulti N` | `::lindex` |
| `lsetList`, `lsetFlat N` | `::tjit::rt::lset` (o resultado vai para a variável pelo `storeScalar` seguinte) |
| `dictGet N`, `dictExists N` | `::tcl::dict::get`, `::tcl::dict::exists` (este devolve `int`) |
| `lreplace4 N 1` / `lreplace4 N 2` | `::lreplace` / `::linsert` |
| `clockRead N` | `::tcl::clock::clicks/milliseconds/microseconds/seconds` (`int`) |

- `invokeReplace N M` (subcomando de ensemble com opções: `string first
  $a $b 3`, `string equal -nocase`…) chama o comando de implementação
  (`::tcl::string::first`) com as palavras depois das M primeiras. Passa
  pela mesma resolução e checagem de quadro das saídas.
- Em C, direto: `numericType` (`string is integer/double/wideinteger/
  entier`, via `Tcl_GetNumberFromObj`, códigos iguais ao
  `INST_NUM_TYPE`) e `tryCvtToBoolean` (`string is boolean`, réplica do
  `ParseBoolean` do Tcl).
- `string is true|false ?-strict?` gera `tryCvtToBoolean; jumpTrue T;
  <ramo falso>; T: not…`. Pelo desvio a string chega a `T`, e pelo ramo
  falso chega um int, ou seja, tipos diferentes no mesmo ponto. Um peephole
  do front-end funde a sequência no opcode sintético `jtBoolOr MODO`: o
  valor booleano da string ou, se não for booleana, `eq ""`/`ne ""`/0/1.
- Operandos que podem mudar de representação interna (*shimmering*)
  passam pelo mesmo mecanismo `Hz`/`RefreshFor` das chamadas. Assim o
  cache de Unicode das variáveis indexadas continua válido.
- `-strict` recusa esses opcodes, com o nome do comando que seria usado.

Continuam recusados, com mensagem, os opcodes que mexem em variáveis ou
no quadro: `dict set/incr/append/lappend`, `dict for/map`, `info exists`,
`lmap`, `{*}` em chamadas, `catch`/`try`, arrays, `upvar`/`variable`.

### `-strict` e `tjit::report`

- `-strict` transforma em erro de compilação toda saída, chamada
  `xcall` e chamada de comando calculado.
- `tjit::report NOME` compila o módulo (se preciso) e devolve
  `module M return T calls {{line L kind direct|module|tcl command C} …}
  escapes N`.

### Invalidação

- Todo comando instalado (stub ou compilado) recebe `trace add command
  {rename delete}`. As trocas feitas pelo próprio pacote rodam com um
  contador `internal` levantado, e os traces as ignoram.
- `proc`/`rename`/`namespace delete` por cima de um `tjit::proc` o tiram do
  controle do jit: sai do registro e do módulo, e o resto do módulo é
  invalidado (recompila na próxima chamada, agora tratando o nome como
  saída).
- Um `tjit::proc` **compilado** renomeado continua funcionando com o nome
  novo, congelado. Um **stub** renomeado vira a `proc` Tcl equivalente
  (corpo original), porque compilar exigiria o registro que ele perdeu.
- Módulos que chamam um proc via `xcall` foram compilados contra a
  assinatura dele. Redefinir ou remover esse proc invalida esses módulos
  também.
- Consequência: se um `tjit::proc` usado como número (`[g $n] + 1`) é
  trocado por uma `proc` comum, o chamador deixa de compilar com a
  mensagem de string usada como número. Com `-onfail interp`, roda
  interpretado.

### Limitações conhecidas

- Chamadas entre módulos passam pelo comando Tcl (`Tcl_EvalObjv`), não
  por chamada C direta via `jitc` `use`/`symbols`.
- `errorInfo` de um erro numa saída mostra o quadro do `apply`
  (`lambda term "args {{*}$args} NS"`), e não ganha as linhas do
  `tjit::proc` (fase 4).
- `yield` dentro do comando chamado falha ("cannot yield: C stack busy").
- O aviso de compilação listando as saídas não foi implementado; o
  `tjit::report` cumpre esse papel sob demanda.

## 17. Variáveis que vivem no Tcl

As variáveis de um `tjit::proc` vivem em C. As de namespace, globais e as
de quem chamou continuam no Tcl, e são acessadas pela API de variáveis.

### Ligação

`variable`, `global`, `upvar` e `namespace upvar` transformam um local
numa **ligação** (`localT` `link`). A variável C guarda o **nome**:

| forma | nome guardado | resolvido |
|---|---|---|
| `variable x`, `global x`, `namespace upvar ns x y` (literais) | absoluto, calculado na compilação (`::ns::x`) | em qualquer quadro |
| `upvar #0 $tok state` | absoluto, calculado na execução (`::` + nome, se relativo) | em qualquer quadro |
| `upvar 1 $name v`, `upvar $name v` | o nome dado | no **quadro corrente**, que é o de quem chamou, porque um `tjit::proc` não empilha quadro |
| `namespace upvar $ns …` (calculado) | `jt_tv_ns` na execução | em qualquer quadro |

- `upvar` com nível 2 ou mais, `#N` com N > 0, ou nível calculado: erro
  de compilação. Juntos são ~3% dos `upvar` do tcllib.
- Um local não pode virar ligação depois de usado como local, nem o
  contrário (por exemplo, ser variável de `foreach`).
- Nomes qualificados literais no corpo (`$::ns::x`, `set ::g 1`,
  `$::arr($k)`) usam o mesmo mecanismo: opcodes `*Stk` com o nome
  literal. Nomes relativos qualificados (`a::b`) são relativos ao
  namespace do proc; o Tcl 9 não cai no global. Nome calculado (`set $n
  1`): erro.

### Acessos

Uma tabela única (`analyze::access`) descreve cada opcode de acesso:
tipo (get, set, incr, append, lappend, exists, unset…), se o nome vem na
pilha e se há elemento de array. Analisador e codegen derivam dela a forma
da pilha. Em C:

- `jt_tv_get`/`jt_tv_set` → `Tcl_ObjGetVar2`/`Tcl_ObjSetVar2` (traces
  incluídos); `incr` lê, soma com checagem de overflow e grava;
  `append`/`lappend` com `TCL_APPEND_VALUE`/`TCL_LIST_ELEMENT`;
  `info exists`, `unset ?-nocomplain?`, `array set` (via `array
  exists`/`array set name {}`).
- **Arrays só em variáveis ligadas.** Arrays locais continuam recusados,
  com sugestão de ligar ou usar dict.
- `array get/names/size/…` (que o Tcl compila como chamada a
  `::tcl::array::SUB nome`) sobre uma variável ligada é chamado direto,
  sem o quadro descartável, com o nome da ligação no lugar do nome local.
  Sobre um nome qualificado literal, também.
- Mensagens de erro: o Tcl as escreve com o nome que recebeu, que é o
  absoluto. `jt_tv_fixerr` troca esse nome pelo do local, no texto e no
  `errorCode`. Quando o alvo não existe, o `errorCode` vira `{TCL READ
  VARNAME}`, como no Tcl, em que a ligação já teria criado o alvo
  indefinido.
- `namespace current` vira a constante do namespace do proc, e
  `namespace origin` é chamado no namespace do proc.

### Chamadas e quadros

- Um `tjit::proc` cujo corpo usa `upvar` relativo (nível 1 ou sem nível)
  **não pode ser chamado de outro `tjit::proc`**, nem direto nem entre
  módulos. Quem chama não tem quadro Tcl para oferecer. É erro de
  compilação no chamador. Chamado do Tcl, funciona.
- Variáveis ligadas são lidas a cada acesso: uma saída para o Tcl que
  mude a variável é vista em seguida.

### Cache de Unicode

Objetos de locais podem ficar visíveis ao código Tcl: parâmetros, valores
gravados em variáveis ligadas ou lidos delas. Por isso, depois de tudo que
pode rodar código Tcl (saídas, chamadas, fallbacks, acessos a variáveis
ligadas, que podem disparar traces), **todos** os caches são
revalidados, não só os dos operandos. Isso custa uma checagem de tipo por
variável em cache, porque a representação Unicode quase sempre continua lá.

### Efeito no tcllib

Procs que compilam: 879 → **1320** (36,6%), sem bugs de compilador. As
recusas por variáveis caíram de 1407 para 226: arrays locais (119),
`uplevel` (46) e `variable` chamado como comando (35). Ver
`research/tcllib-survey/README.md`.

## 18. Números dinâmicos

Antes, um valor string (parâmetro sem tipo, resultado de `lindex`, de uma
saída para o Tcl…) usado como número era erro de compilação: o Tcl decide
em tempo de execução se é int ou double. Agora o compilador gera essa
decisão.

### O tipo `num`

- Um `num` é um int ou um double, decidido em tempo de execução. Em C são
  três variáveis: a tag (`0` int, `1` double), o inteiro e o double. Na
  pilha, os nomes são os dos slots que já existiam (`s<k>t`, `s<k>i`,
  `s<k>d`). Por isso, converter um int ou um double em `num` num ponto de
  junção é só ajustar a tag.
- Surge de strings em contexto numérico, de operações com `num` e de
  junções int + double (pilha ou variável), que antes eram erro.
- Resultados: `+ - * / **` com `num` dão `num`, ou `double` se um lado é
  double estático. Os operadores só de inteiros (`& | ^ << >> % ~`) dão
  `int`; um operando double é erro em tempo de execução, como no Tcl. `abs`,
  `min` e `max` dão `num`; `int()`, `round()`, `wide()`, `bool()` dão
  `int`; `double()` e as funções de ponto flutuante dão `double`.

### Conversões, com as regras e as mensagens do Tcl 9.0

- `jt_num`/`jt_int` usam `Tcl_GetNumberFromObj`. Os erros reproduzem
  `IllegalExprOperandType`: `cannot use non-numeric string "abc" as left
  operand of "+"`, `… floating-point value "1.5" as right operand of
  "^"`, `cannot use a list as …`, `non-numeric floating-point value
  "nan"`, com o mesmo `errorCode` (`ARITH DOMAIN …`).
- Funções matemáticas: `expected number but got "abc"` (como `abs()`) e
  `expected floating-point number but got "abc"` (como `sqrt()`).
- Parâmetros tipados, retornos declarados e `incr` recebendo `num`:
  `expected integer but got "1.5"`.

### Comparações decididas em tempo de execução

`<`, `==` e afins entre uma string e outra string, ou entre uma string e um
número, seguem a regra do Tcl: comparação numérica se os dois lados são
números e nenhum é vazio, senão comparação de strings. NaN não é ordenado
(só `!=` é verdadeiro). Helpers: `jt_cmp_oo` (dois objetos), `jt_cmp_on`
(objeto e número, sem encaixotar o número quando o objeto é numérico),
`jt_cmp_nn` (dois `num`). Comparações contra constantes não numéricas
continuam sendo comparações de strings diretas (§15).

### Variáveis

- int + double na mesma variável → `num`.
- Número + string na mesma variável → a variável é string, e o número é
  formatado ao ser gravado (`set v $s; set v [expr {$v * 2}]`). Antes era
  erro. `append`/`lappend` numa variável numérica também a tornam string.
- Um proc sem retorno declarado que devolve `num` devolve um valor Tcl (o
  número encaixotado).

### Divergências conhecidas

- **`x ** 1`**: o Tcl devolve o operando como está (`0x1F ** 1` →
  `0x1F`); o jit devolve o número canônico (`31`). Só aparece com strings
  numéricas fora da forma canônica.
- **Operandos bignum** dão o erro de overflow mesmo quando o resultado
  caberia em 64 bits (`99999999999999999999 & 1`). Resultados bignum já
  eram erro (§14).

### Testes e efeito

- `tests/numbers.test`, diferencial: aritmética e operadores de bits com
  strings (inclusive `""`, `abc`, listas, `nan`, `1e400`, `0x1F`, `" 4 "`),
  comparações decididas em tempo de execução, condições, funções
  matemáticas, `min`/`max` mistos, variáveis int/double, retornos, parâmetros
  tipados e um CRC sobre uma tabela de strings.
- Dois bugs de codegen apareceram nos testes e foram corrigidos: a variável
  do índice do proc sobrescrita (o nome da função C saiu `JT_i0`) e
  `max(int, double)` pelo caminho estático.
- tcllib: 1320 → **2017 procs compilando (55,9%)**, sem bugs de compilador.

## 19. Backend próprio: libjtmir (MIR)

O jitc (Cyan Ogilvie) deixou de ser obrigatório. O backend padrão agora é
`libjtmir`, uma extensão nossa (`native/jtmir.c`, ~450 linhas) sobre o
**MIR oficial** (`vnmakarov/mir`, MIT), com o compilador C dele, o
c2mir. O jitc continua como backend opcional. Ver
`research/c2mir-proto/README.md` para o caminho até aqui.

### Por que trocar

Medido no mesmo C gerado (Ryzen 7 3700U, Tcl 9.0.2):

| | jitc 0.9 | libjtmir |
|---|---:|---:|
| compilação de módulo, Tcl aquecido | 22,7 ms | 10,2 ms |
| código gerado: sumsq / fib / collatz / gcdsum / mandel | 68× / 61× / 64× / 24× / 89× | 68× / 65× / 64× / 25× / 114× |
| varredura JSON ÷ validador re2c em C | 4,56× | 4,55× |
| RSS em 400 recompilações | 22 MB | 12 MB |

Além disso, há uma dependência a menos: um projeto mantido por uma pessoa,
apoiado em dois forks próprios, sai de cena. Fica só o MIR oficial,
fixado num commit.

### Como funciona

- **Runtime dividido**: `lib/rt.h` (macros, funções inline pequenas,
  protótipos) e `lib/rt_impl.c` (os 51 helpers). No jitc os dois vão como
  texto em cada módulo, como antes. No libjtmir os helpers são compilados
  uma vez, com gcc, dentro da extensão.
- **Cabeçalho mínimo**: `lib/rt_tcl.h` é gerado por
  `tools/gen_rt_tcl.tcl` a partir do `<tcl.h>` instalado (tipos,
  constantes, 34 protótipos; o gerador confere que eles batem com o
  `<tcl.h>` e que o `rt.h` compila só com eles). Processar o `<tcl.h>`
  custava 36 ms por módulo ao c2mir. Se o Tcl em uso for de outra versão,
  o módulo inclui o `<tcl.h>` completo (mais lento, correto).
- **Símbolos sem `dlsym`**: o gerador também emite `native/rt_syms.h`. A
  API do Tcl é resolvida pela **tabela de stubs** (`tclStubsPtr->tcl_X`),
  a libm e os helpers pelos próprios endereços na extensão. Funciona com
  um Tcl estático (tclkit), e a extensão usa stubs (`-DUSE_TCL_STUBS`,
  `libtclstub`).
- **Peephole de saltos**: o c2mir compila `if (c) goto L;` como desvio
  invertido em volta de um salto, e o gerador do MIR mantém o salto extra.
  Como o código gerado é feito desses gotos, isso custava 25–30% no
  collatz e na varredura JSON. A extensão reescreve o padrão para um
  desvio direto antes de carregar o módulo. Só desvios de inteiros (com
  NaN, inverter uma comparação de ponto flutuante a muda) e só quando os
  rótulos removidos não têm outras referências.
- **Rótulos**: o codegen emite `L58: ;`. Uma declaração logo após um
  rótulo só é válida em C23, e o c2mir é C11.
- **Unidades**: cada compilação é um contexto MIR. Ele vive enquanto
  houver o handle ou um comando ligado a ele; o último libera o código.
  Os handles são por interpretador.
- **Threads**: o estado de erro do MIR (`jmp_buf`, mensagens) é por thread.
  Testado com 8 threads compilando e recompilando ao mesmo tempo (960
  compilações, sem erros). A restrição antiga continua: um módulo
  compilado só pode ser usado pela thread que o criou (tabelas de
  literais estáticas, §15).
- **Erros de compilação** (bugs do gerador, em princípio) vêm com a linha
  do C e um `^` na coluna. Símbolos não resolvidos dão `JTMIR LINK`.
- `tjit::dump mir NOME` mostra o MIR do módulo.
- (Havia `tjit::configure -backend mir|jitc` e `$JT_BACKEND`; saíram com
  o jitc, §56.)

### Build

    cd native && make      # baixa o MIR no commit fixado, compila ../lib/libjtmir.so

O Makefile acha o `tclConfig.sh` pelo `tclsh` (`TCLSH=…` para outro) e usa
`TCL_INCLUDE_SPEC` e `TCL_STUB_LIB_SPEC`.

### Verificação

- As 6 suítes passam nos dois backends, com `JT_LINT=1`, que agora compila
  cada módulo com gcc nas duas montagens (cabeçalho completo e mínimo).
- AddressSanitizer (só no nosso C: extensão e helpers) limpo nas suítes, no
  teste com 8 threads e nos caminhos de erro.

### Falta

- Depuração (`-g`, linhas do Tcl no código gerado): fase 4.
- Build em Windows e macOS (o Makefile assume um toolchain Unix).
- O MIR suporta x86_64, aarch64, ppc64, s390x e riscv64. Só x86_64 foi
  testado.

## 20. Variáveis possivelmente não definidas e variáveis passadas por nome

### Locais que podem não estar definidos

- Ler uma variável local que não foi definida em todos os caminhos deixa de
  ser erro de compilação. A leitura checa em tempo de execução e falha com o
  erro do Tcl (`can't read "x": no such variable`, `TCL READ VARNAME`).
  Variáveis `obj` usam `NULL` para "não definida"; as numéricas, uma flag
  `v<i>_ok`, criada só para as variáveis que precisam dela.
- `info exists` e `unset ?-nocomplain?` em locais (eram recusados), com as
  mensagens do Tcl (`can't unset "x"…`, `TCL UNSET VARNAME`).
- **Bug corrigido:** `if {$c} { set n 5 }; incr n` começava do 0 mesmo
  quando `n` estava definido (resultado errado em silêncio). Agora usa o
  valor, se houver.

### Locais passados por nome a comandos Tcl

Uma saída para o Tcl roda num quadro descartável (§16). Um comando que
escreve na variável de quem chama (`getByte data tag`, com `upvar 1`)
escrevia nesse quadro, e o valor se perdia. **Isso era um resultado errado
em silêncio**, não uma recusa.

Agora, quando um argumento literal de uma saída é o nome de uma variável
local (ou `NOME` / `NOME(...)` de uma variável ligada), a chamada passa por
um lambda que:

1. faz `upvar` das ligações (`#0` para nomes absolutos; `1`, o quadro de
   quem chamou o `tjit::proc`, para os outros);
2. cria as locais no seu quadro, com os valores atuais (as não definidas
   ficam não definidas);
3. chama o comando;
4. devolve `{resultado {definida? valor ...}}`, e o C grava os valores de
   volta nas locais (ou as marca como não definidas).

A análise trata essas locais como `obj` e possivelmente não definidas
depois da chamada. Isso cobre procs com `upvar`, `binary scan`, `regexp`
com variáveis de captura, `regsub` com variável, `scan` com variáveis e
`gets chan var`. A checagem de quadro (§16) só recusa essas formas quando o
nome da variável é calculado.

Custo e limites: só as chamadas que nomeiam locais pagam o espelhamento. Um
literal igual ao nome de uma local é espelhado mesmo que não seja usado
como nome (é correto, só custa). `uplevel` com um script que menciona
variáveis continua recusado.

### Outros

- `expr {$s}` (opcode `tryCvtToNumeric`) sobre uma string: se ela é
  numérica, vira o número na forma canônica (`0x10` → `16`); se não, fica
  como está; NaN é erro de domínio; bignum fica como está. Era recusado.
- **Bug corrigido:** um parâmetro tipado (`n:int`) cuja variável também
  recebe strings gerava C inválido (`v0 = p0`, inteiro num ponteiro). O
  MIR aceitava em silêncio; o `JT_LINT` pegou. Agora o parâmetro é
  encaixotado na entrada.

### Efeito no tcllib

2017 → **2370 procs compilando (65,6%)**, sem bugs de compilador. As
recusas por variável possivelmente não definida sumiram (eram 290), e as
por comandos que escrevem variáveis caíram de 216 para 42.

## 21. Índices vindos de strings, catch/try, return -options

### Índices

- Um índice que é uma string não constante (`end-$k` já montado, `$i`
  sem tipo) é convertido em tempo de execução com `Tcl_GetIntForIndex`
  (`jt_index`), com o erro do Tcl (`bad index "x": must be
  integer?[+-]integer? or end?[+-]integer?`). Um índice `num` também; um
  double dá esse mesmo erro.
- `lindex` com índice string segue a regra do Tcl de que o índice é uma
  **lista de índices** (`jt_lindex`): um índice só, pelo caminho rápido;
  vários ou nenhum, pelo próprio `::lindex` (`lindex $l ""` devolve a lista).

### catch e try

- Dentro de uma faixa `catch` do bytecode, **todo desvio de erro** do C
  gerado vai para o tratador da faixa: `label` troca `E_out` (e `E_ovf`,
  `E_div0`…) por `E_out_c<i>` de acordo com a faixa mais interna em que a
  instrução está. O tratador põe o código em `_jtcode`, libera os valores
  próprios da pilha acima da profundidade em que a faixa começou e segue
  para o alvo do catch. Isso vale também para erros de chamadas diretas
  entre `tjit::proc`, saídas para o Tcl e helpers.
- `pushResult`, `pushReturnCode`, `pushReturnOpts` (`Tcl_GetReturnOptions`
  com `_jtcode`), e `endCatch` limpa o resultado, como no Tcl.
- `break`/`continue` dentro de um catch viram os códigos 3 e 4. `return
  valor` dentro de um catch vira o código 2, com as opções `-code 0 -level
  1`; é assim que o `try` repropaga um `return` de um tratador.
- Análise: o `beginCatch` cria uma aresta para o alvo com a pilha desse
  ponto, com os empréstimos materializados. As variáveis definidas dentro
  da faixa podem não estar definidas no alvo, e as leituras depois do
  catch checam isso em tempo de execução (§20).
- **`try`** usa as mesmas faixas, mais `dict set` numa variável temporária
  (`-during`) e `returnStk`. `on error`, `trap`, `on ok`, `on break` e
  `finally` funcionam.

### return -options e dict set em locais

- `returnStk` (`return -options $o $v`, `return -code $c`):
  `-level 0 -code ok` segue com o valor; `-level 1 -code ok` retorna do
  proc; `-code error` levanta o erro com as opções. Outros códigos e níveis
  dão um erro explicando que não são suportados.
- `dict set` numa variável local, que antes era recusado. A variável é
  copiada se estiver compartilhada; o erro de um valor que não é dict é o do
  Tcl.
- `dict getdef` pelo fallback.

### Junções número + string na pilha

Um ponto de junção com número (ou char) num caminho e string no outro
(`catch {expr …} m`, `$c ? $x : "-"`) era recusado. Agora o valor vira
string e o número é encaixotado na aresta.

### Correções no caminho

- `incr` de uma variável ligada por um `num` não tinha código (erro interno
  do gerador, visto no levantamento em `::yaml::_ungetc`).
- `jt_num_int` usa a conversão do próprio Tcl, com a mesma mensagem e o
  mesmo `errorCode` (`TCL VALUE INTEGER`).
- O cabeçalho mínimo ganhou `TCL_RETURN`, `TCL_BREAK`, `TCL_CONTINUE`; o
  `JT_LINT` com o cabeçalho mínimo pegou a falta.

### Efeito no tcllib

2370 → **2575 procs compilando (71,3%)**. As recusas por `catch`/`try` (189)
sumiram.

## 22. Escotilha: tjit::tcl

`tjit::tcl ?nomes? script` roda `script` interpretado, no meio de um
`tjit::proc`, para o que o compilador recusa (`uplevel`, `subst`, `eval`,
arrays locais…) sem ter de mover o trecho para uma `proc` à parte.

```tcl
tjit::proc f {s} {
    set n [string length $s]          ;# compilado
    tjit::tcl {s count} {              ;# interpretado
        foreach c [split $s ""] { incr tmp($c) }
        set count [array size tmp]
    }
    list $n $count                    ;# compilado, vê o novo count
}
```

- O compilador trata a chamada como uma saída para o Tcl (§16) com
  espelhamento de variáveis (§20). As locais listadas em `nomes` (ou, se a
  lista for omitida, todo identificador do script que seja nome de uma
  local) são criadas no quadro da chamada; o script roda nesse quadro
  (`uplevel 1`), e os valores finais voltam para as variáveis em C (as
  apagadas ficam não definidas). Variáveis ligadas (`variable`, `upvar`)
  com esses nomes são ligadas no quadro.
- O resultado de `tjit::tcl` é o do script; erros propagam com a mensagem e
  o `errorCode` do script. `return`, `break` e `continue` dentro do script
  são erro (`TJIT ESCAPECODE`): afetariam só o quadro descartável.
- Com um script calculado, a lista de nomes é obrigatória.
- Fora de um `tjit::proc`, `tjit::tcl` só roda o script no quadro de quem a
  chamou. O mesmo código vale como Tcl comum.
- `tjit::report` lista o `tjit::tcl` entre as saídas, e `-strict` o recusa,
  como qualquer saída.

## 23. Arrays locais, uplevel, variable $nome, upvar 0

### Arrays locais

Um local usado com operações de array (`set a($k) …`, `incr cnt($c)`,
`array set a …`) vira um **array privado do Tcl**, com um nome único por
chamada (`::tjit::la::<n>_<nome>`). Ele é criado na entrada (só o nome:
a variável nasce no primeiro uso) e apagado em todas as saídas, normais ou de
erro. Com isso:

- todas as operações reaproveitam o caminho das variáveis ligadas (§17):
  elementos, `incr`/`append`/`lappend`, `info exists`, `unset`, `array
  get/set/names/size/exists`;
- passar o array por nome a outro proc (`sumarr sq`, com `upvar 1 $name a`
  lá dentro) funciona pelo espelhamento (§20), que faz o `upvar #0` para o
  nome privado;
- recursão não colide, porque cada chamada tem o seu nome;
- as mensagens de erro citam o nome local (`can't read "sq(99)": no such
  element in array`).

A classificação é feita antes da análise, olhando todas as operações de
array do bytecode, para que todo uso (inclusive por nome) já veja o array.
Uma ligação por `variable`/`upvar` encontrada depois prevalece. O custo:
cada acesso passa pela API de variáveis do Tcl, mais a criação e a remoção
por chamada.

### uplevel

`uplevel ?nível? script` é uma saída para o Tcl. O lambda da saída ocupa o
lugar que seria o quadro do `tjit::proc`, então qualquer nível relativo cai
onde cairia no Tcl (`uplevel 1` → quem chamou). Um proc que usa `uplevel`
relativo, como um que usa `upvar` relativo, não pode ser chamado
diretamente de outro `tjit::proc` (§17).

### variable $nome e upvar 0

- `variable $nome` (nome calculado; os literais já eram compilados) é uma
  saída para o Tcl no namespace do proc: cria a variável de namespace. A
  local de mesmo nome (a cauda) não existe no `tjit::proc`; uma leitura dela
  por nome literal dá erro em tempo de execução.
- `upvar 0 $nome v` com nome qualificado (o padrão `variable $token; upvar 0
  $token state` do md5/sha1) equivale a `upvar #0`. Com nome não qualificado
  (uma local do próprio proc), dá erro em tempo de execução
  (`TJIT UPVAR0`).

### Efeito no tcllib

2575 → **2827 procs compilando (78,3%)**, sem bugs de compilador. As
recusas por variáveis caíram de 357 para 22.

## 24. eval, subst, info level, rand(), namespace which, retornos mistos

- **eval / subst** com script calculado: saídas para o Tcl com espelhamento
  de variáveis (§20). Com palavras literais, são espelhadas as locais citadas
  no texto; com uma palavra calculada, **todas** as locais, porque não dá
  para saber quais o script usa. Essas locais ficam `obj` (mais lentas),
  só nos procs que fazem isso, que costumam ser código de cola. O `eval`
  pode escrever em locais (`eval {incr x}`).
- **info level**: `info level` e `info level N` (N ≠ 0) chamam helpers
  diretamente do C, sem quadro no meio, então os níveis caem onde cairiam no
  Tcl. `info level 0` devolve as palavras da chamada, montadas na entrada a
  partir dos parâmetros (antes de serem alterados), com o nome qualificado
  do proc. **Divergência**: o Tcl devolve o nome como foi digitado na
  chamada. Um nível calculado que valha 0 é erro.
- **Funções matemáticas sem C próprio** (`rand()`, `srand()`, `isqrt()`,
  as definidas pelo usuário em `::tcl::mathfunc`) chamam as do Tcl, que
  guarda a semente por interpretador.
- **namespace which -command** é resolvido no namespace do proc.
- **variable ::ns::${x}::nome**: a ligação usa o nome calculado, tornado
  absoluto em tempo de execução.
- **Retornos mistos**: um proc sem tipo declarado que devolve números e
  strings (ou nada em algum caminho) devolve string, como no Tcl. Antes era
  preciso declarar o tipo. Um proc em que nenhum caminho retorna (todos dão
  erro) também compila.

### Efeito no tcllib

2827 → **3314 procs compilando (91,8%)**, sem bugs de compilador.

## 25. Cauda longa: nomes calculados, expr $e, {*}, lmap, regexp

- **Nomes de variável calculados** (`set $n v`, `set $n`, `incr $n`,
  `append`/`lappend $n`, `info exists $n`, `unset $n`, e `regexp`/`scan`/
  `regsub`/`gets`/`binary scan` ou `set`/`incr`… chamados como comando com
  nomes calculados): o comando Tcl roda com **todas** as locais espelhadas no
  seu quadro (§20), já que o nome pode ser o de qualquer uma. Variáveis que
  essas chamadas criam e que não são locais do proc (`set $v 10` com `v` =
  `c`) ficam num dicionário por execução (`_jtdyn`), repassado às próximas
  chamadas desse tipo, como o quadro do Tcl as manteria.
- **expr $e** (`exprStk`): o `expr` do Tcl, com todas as locais espelhadas.
- **{*}**: um marcador na pilha abstrata no `expandStart`, as palavras
  expandidas marcadas no `expandStkTop`, e o `invokeExpanded` vira uma saída
  para o Tcl cujo vetor é montado em tempo de execução
  (`Tcl_ListObjAppendList`), inclusive com o próprio comando expandido
  (`{*}$callback $dados`) e com a mensagem do Tcl para uma lista inválida.
- **lmap**: o laço do `foreach`, mais o acumulador; o `lmap_collect` acha o
  acumulador pelo laço que os valores de estado do foreach marcam.
- **regexp com padrão literal** (o opcode `regexp` do Tcl): em C, com
  `Tcl_GetRegExpFromObj` e `Tcl_RegExpExecObj`.

### Continua recusado

`switch` com padrões escapados (o Tcl não o compila, e as cláusulas são
scripts no quadro do proc), `return -level 2` e outros códigos (exigem
quadros reais), `vwait` e `trace` em variáveis, `dict append/lappend/incr`
em variáveis. Para esses casos, há a escotilha `tjit::tcl` (§22).

### Efeito no tcllib

3314 → **3467 procs compilando (96,0%)**, sem bugs de compilador.

## 26. Benchmark com o tcllib: o que ele mostrou

`bench/tcllib.tcl` roda pacotes do tcllib interpretados e depois com todos
os procs do pacote como `tjit::proc` (um módulo por namespace, sem tipos; um
proc que o módulo não compila volta a ser proc) e confere que o resultado é
idêntico. A primeira rodada achou erros, lentidões e um limite.

### Erros corrigidos

- **Literais com NUL**: `\0` virava um byte zero dentro da string do Tcl,
  que guarda U+0000 como `C0 80`. Corrompia o heap (`split $s \0` no csv).
- **Variável `args` espelhada**: o lambda das chamadas com locais passadas
  por nome tinha um parâmetro `args`, que a local `args` do proc
  sobrescrevia (`eval [list cmd] $args` no crc16).
- **`regexp/regsub -start N`**: o `N` era tomado como nome de variável
  calculado, e a chamada espelhava todas as locais pelo caminho lento.

### Desempenho

- **Nível de otimização por função** (`jtmir -big`): funções com mais de
  8000 instruções MIR são geradas em `-O1`. O gerador do MIR cresce mais que
  linearmente com o tamanho da função: o `MD5Hash` do tcllib (desenrolado,
  ~31700 instruções) levava 7 s em `-O2` e leva 1,5 s. A escolha é feita
  quando a função é gerada (na primeira chamada, no modo preguiçoso).
- **Chamadas para o Tcl sem `apply`**: o comando roda num quadro de proc
  empilhado em C (`Tcl_PushCallFrame`; no Tcl 9, stubs internos 129/128,
  também exportados pela biblioteca) no namespace do proc. As locais
  passadas por nome são criadas nesse quadro em C (`Tcl_SetVar2Ex`,
  `Tcl_UpVar2`) e lidas de volta depois. Antes era um lambda com laços em
  Tcl. Uma chamada simples ficou mais barata que no interpretador (0,22
  contra 0,25 µs); `regsub` com variável de saída passou de 3,5 para 1,4 µs
  (interpretado: 0,9). Se os stubs internos não existirem, o mesmo trabalho
  é feito por um comando C (`::tjit::rt::here`) dentro de um `apply`.
- **Valores passados por nome são movidos para o quadro**: a variável do
  quadro fica com a única referência, e o comando pode alterar o valor no
  lugar (`dict set`/`lappend` através de `upvar`), como no Tcl, em vez de
  duplicá-lo a cada chamada. A leitura de volta acontece também depois de
  um erro (o que o comando mudou fica, como no Tcl). Se a local também é
  operando da chamada (`regsub ... $s ... s`), ela é passada com uma
  referência a mais, porque o comando pode sobrescrever a variável e ainda
  ler o argumento.
- **`lset` de uma lista local** guardada de volta na mesma variável
  (`lset s $i $v`): em C e no lugar quando a lista não é compartilhada.
  Antes era um proc Tcl que copiava a lista inteira (rc4: 0,3× → 1,5×).
- **`string map` de um par** (o opcode `strmap`): em C.
- **Cache de Unicode preguiçoso**: depois de uma chamada para o Tcl, o
  cache das variáveis é só marcado como velho e é refeito no próximo uso.
  `string length` sozinho não põe mais a variável no cache, e `append` também
  não. Antes, `binary scan $data` num laço convertia `data` de bytes para
  Unicode e de volta a cada iteração (blowfish: 0,2× → 2,6×).
- **`subst -nocommands -novariables`** não espelha variáveis.

### Aritmética modular

Os bits baixos de `a+b`, `a-b`, `a*b`, `a<<n`, `a|b`, `a^b`, `a&b`, `~a`
dependem só dos bits baixos dos operandos, e os de `a>>n` (n constante),
dos bits baixos mais n. Uma análise calcula quantos bits de cada valor são
usados: `& c` com `c` literal não negativo usa o tamanho de `c`; os
operadores acima repassam o que o seu resultado usa; qualquer outro uso
(comparação, chamada, retorno, operando direito de um shift) usa todos. A
análise segue valores pela pilha em trechos sem desvios e por locais que só
aparecem em `loadScalar`/`storeScalar` e nunca são espelhadas. `+ - * <<`
cujo resultado é usado em até 64 bits são calculados módulo 2^64, sem erro
de overflow: os bits usados são os que o Tcl obtém com bignums. Exemplo:
`((x << n) | (x >> (32 - n))) & 0xFFFFFFFF`.

### O limite: bignums

md5, sha1, crc32 e crc16 do tcllib não rodam compilados. O código deles
supõe o `int()` de antes do Tcl 8.5, que truncava, e no Tcl 9 os valores
crescem além de 64 bits: o estado do md5 e do sha1 acumula sem máscara
entre blocos (`incr state(C) $C`), e o crc usa `signbit = 1 << 63`. O
resultado final sai certo no Tcl porque ele usa bignums. Compilados, dão o
erro de overflow documentado (nunca um resultado errado).

### Também

- Cada erro que sai de um `tjit::proc` acrescenta `(tjit::proc "nome")` ao
  `errorInfo`, uma linha por proc compilado na pilha.
- Os patches locais no gerador do MIR deixaram de ser necessários com o
  `-big`, e o build volta a usar o MIR sem alterações.

## 27. Versões do Tcl 9, CI e argumentos compartilhados

### Uma build para todo Tcl 9

A `libjtmir` usa stubs, então uma build serve para qualquer Tcl 9 desde
que o código só use slots que existam em todos. Testado com a lib
compilada no 9.0.2 rodando no 9.0.0 e no 9.1.0:

- **Cabeçalho mínimo** (`rt_tcl.h`): era aceito só no patchlevel exato
  em que foi gerado; em outro, o módulo incluía o `<tcl.h>` completo, e
  esse caminho quebrava no MIR (`Tcl_Panic` não resolvido). Ele só tem
  tipos e protótipos públicos, que o Tcl mantém compatíveis dentro da
  versão maior, então agora vale para qualquer 9.x.
- **Slots removidos no 9.1**: `Tcl_GetBooleanFromObj` (32) e
  `Tcl_GetString` (340) viraram macros sobre `Tcl_GetBoolFromObj` e
  `Tcl_GetStringFromObj`, que existem no 9.0 também. O código gerado
  passou a usar estes (`JT_GETBOOL` no `rt.h`). As outras 37 funções do
  Tcl que o código gerado chama têm o mesmo slot no 9.0 e no 9.1, e os
  slots internos 128/129 (`Tcl_PopCallFrame`/`Tcl_PushCallFrame`) também.
  Cuidado: o `gen_rt_tcl.tcl` recolhe todo nome `Tcl_*` do `rt.h`,
  inclusive de comentários.

### Bytecode do 9.1

O 9.1 tirou o sufixo das formas de 4 bytes (`push4` → `push`), que a
normalização já removia, e trouxe opcodes novos:

| opcode | uso | tratamento |
|---|---|---|
| `swap` | `try`, `return` | `reverse 2` no front-end |
| `isEmpty` | `$x eq ""` | em C: tamanho zero (char: `-1`; números nunca) |
| `jumpTableNum` | `try` (código de retorno) | tabela de saltos com chaves inteiras |
| `errorPrefixEq N` | `try … trap` | helper `jt_errprefix` |
| `uplevel` | `uplevel nível script` | a mesma saída para o Tcl do 9.0, com o nome `uplevel` |
| `dictPut` | `try`, `error … info code` | fallback de opcodes: `dict replace` |
| `tailcallList` | `tailcall` | recusado, como no 9.0 |

As 6 suítes passam, com `JT_LINT=1`, no 9.0.0, no 9.0.2 e no 9.1.0.

### Bug corrigido: argumentos alterados no lugar

Numa saída para o Tcl, literais e valores de variáveis iam emprestados,
com uma única referência (a da variável ou da tabela de literais). O
comando chamado os via como não compartilhados e podia alterá-los no
lugar, como o Tcl permite: `linsert $l 0 x` mudava `l`, e
`dict replace {} b 2` mudava o literal `{}` do módulo, o que mudava o
resultado das chamadas seguintes. **Era resultado errado em silêncio**,
também no 9.0; apareceu no 9.1 porque o `try` passou a usar `dictPut`
sobre o literal `{}`, que acabou contendo a si mesmo. Agora cada argumento
emprestado ganha uma referência durante a chamada, como na pilha do
interpretador. Temporários próprios continuam podendo ser alterados no
lugar. Teste: `calls.test` out-2.1.

### CI

- `tests.yml`: compila o Tcl (9.0.0, 9.0.4 e 9.1.0, em cache) e o
  backend, e roda `tests/all.tcl` com `JT_LINT=1`. O `all.tcl` roda cada
  suíte num processo e sai com status 1 se houver falha ou relatório do
  lint (o `cleanupTests` do tcltest não muda o status de saída).
- `book.yml`: compila o livro (`docs/book`) com o mdBook e publica no
  GitHub Pages.

### Correção

Os benchmarks e o levantamento usam o **tcllib 2.0** instalado
(`/usr/share/tcl9.0/tcllib-2.0`), não os fontes em `../tcllib` (1.21),
cujos `pkgIndex.tcl` exigem Tcl 8.5–8.x e não carregam no Tcl 9.

## 28. -inline e -noinline

O nível A do §7, com o que o MIR oferece. Ele faz inline de uma chamada
direta quando a função chamada tem até 50 instruções (`MIR_CALL`), até 200
se foi declarada `inline` (`MIR_INLINE`) e sempre se é
`__attribute__((always_inline))` (`MIR_INLAY`). Uma chamada por ponteiro
nunca é inlined. O c2mir não tem `noinline`.

- `-inline`: a porta tipada vira `static inline
  __attribute__((always_inline))`. Se o proc está num ciclo de chamadas
  diretas do módulo (recursão direta ou mútua), recebe só `static inline`:
  com `always_inline`, o MIR expandiria A→B→A sem fim (ele só pula a
  chamada da função a ela mesma).
- `-noinline`: o módulo declara `static int (*volatile JTp<i>)(...) =
  JT<i>;` e as chamadas de outros procs passam por ele. A porta Tcl
  continua chamando direto.
- Sem opção: como antes; o MIR decide.

Medido (laço de 3 milhões de iterações chamando dois procs pequenos):
`-inline` 29,5 ms, padrão 32,9 ms, `-noinline` 40,0 ms. O ganho do
`-inline` é pequeno porque o MIR já fazia inline de procs desse tamanho, e
porque a chamada inlined ainda passa o retorno por ponteiro (`rv`) e testa
o código de erro e a profundidade. O nível B do §7 (inline no IR, com
especialização por tipos e constantes) continua para o futuro.

Teste: `calls.test` inline-1.1 (resultados, e o especificador de cada
porta no C gerado, inclusive os casos recursivos).

## 29. Cache de compilação

A análise e a geração de C são escritas em Tcl e, com o c2mir, dominam o
tempo de compilação. No `statistics` do tcllib (164 procs, 3,8 s): análise
1,4 s, codegen 0,7 s, MIR 1,3 s.

### O que é guardado

Uma entrada `{deps infos csrc mir}`: o resultado da análise, o C gerado e,
no backend mir, o **MIR binário** do módulo depois do peephole
(`jtmir::compile … -mirout var`, com `MIR_write_with_func`). Num acerto, o
módulo é carregado com `jtmir::compile bytes -mir 1` (`MIR_read_with_func`),
sem análise, sem codegen e sem o compilador C. No backend jitc, só a
análise e o C.

### A chave

- O bytecode de cada proc **como o Tcl o compilou** (instruções,
  literais, variáveis, exceções, aux), a assinatura e o namespace. Usar o
  bytecode, e não só o texto, cobre um comando redefinido no namespace que
  mude o que o Tcl compila em linha.
- A versão do Tcl, o backend, `-opt`, o nome do módulo e uma impressão
  digital do compilador (CRC32 de cada arquivo de `lib/`, inclusive a
  `libjtmir`, que fixa a versão do MIR).
- O nome do arquivo é CRC32 + Adler-32 da chave; o arquivo guarda a chave
  inteira, comparada na carga.

### Dependências

O resultado também depende do que a resolução de comandos viu fora do
módulo: se um nome era `tjit::proc` (com que assinatura e módulo) ou um
comando. O `resolve` registra cada nome consultado com o seu estado
(`DepState`), e um acerto confere todos de novo; se algum mudou, o módulo
é recompilado e a entrada substituída. É a única consulta ao ambiente que
a análise faz.

### Disco

- Diretório: `-cache` (`$JT_CACHE`, senão `$XDG_CACHE_HOME/tjit`,
  senão `~/.cache/tjit`); vazio guarda só em memória.
- Arquivo: a lista `{chave entrada}` em UTF-8, comprimida com zlib, escrita
  num temporário e renomeada (leitores nunca veem meio arquivo).
- Arquivo ilegível, chave diferente ou MIR que não carrega: recompila e
  regrava.
- `tjit::cache info|clear`. As suítes rodam sem cache em disco, salvo com
  `JT_CACHE`; `cache.test` testa o cache em processos separados.

### Efeito

`statistics`: 3,8 s → **0,9 s** com o cache (MIR 0,44 s: leitura e link;
o resto é o carregamento do bytecode e a chave). Um módulo pequeno: 19,6
ms → 1,8 ms na parte do MIR. A entrada do `statistics` ocupa 1,9 MB.

Módulos que não compilam (recusas) não são guardados.

## 30. regexp e regsub na forma por valor

O csv do tcllib chama `regsub ... line` e `regexp -indices ... -> start
end` por linha. Com variáveis por nome, cada chamada empurrava um frame,
movia as locais para ele e as lia de volta (§25).

### A reescrita

`FrameCheck` reconhece `regexp`/`regsub` com as opções escritas por
extenso (nada de abreviação, que deslocaria `-start valor`), `--` ou um
padrão literal (uma palavra calculada na posição do padrão poderia ser
lida como opção) e devolve `{vform cmd first indices}`. Ficam de fora
`regexp -all/-inline/-about` e `regsub -command` (o prefixo resolveria no
namespace global). `resolve` só a mantém se o comando encontrado for o
`::regexp`/`::regsub` do núcleo.

`VForm`, na análise, exige que cada nome seja uma local simples (sem `::`,
sem `(`, não ligada por `upvar`/`global`/`variable`); um nome que não é
local do proc (o `->` do idioma) é descartado, como no frame temporário.
No `regsub`, a instrução seguinte tem que ser `pop`: a forma por valor
devolve a string, não a contagem.

### O código

- `regexp`: chama `::regexp -inline ...` sem os nomes, com `jt_escape`
  (sem frame: a forma por valor não toca em variáveis nem resolve nomes).
  Lista vazia: sem casamento, variáveis intactas, resultado 0. Senão o
  elemento k vai para o k-ésimo nome, e `""` (ou `{-1 -1}` com
  `-indices`) além das subexpressões, como o Tcl faz.
- `regsub`: chama sem o nome e atribui a string à local.
- Tipos: as locais viram `obj`; no `regexp` continuam possivelmente não
  definidas (sem casamento não as toca), no `regsub` ficam definidas.

### Efeito

Pouco no tcllib: o perfil do csv e do json é dominado pelo motor de
expressões regulares do Tcl (`miss`, `getVacantSS`, `longest`) e pelo
`string map`, o mesmo código C nos dois modos; o csv fica em ~1×. O json
tem os procs `parse*` com `upvar` de nome calculado, que ficam
interpretados. O ganho é para laços próprios: `foreach l $lines { if
{[regexp {^(\w+)=(\d+)$} $l -> k v]} ... }` com 20 000 linhas caiu de ~140
ms (espelhando) para ~105 ms; interpretado, ~115 ms. O resto é o motor de
regex.

## 31. Variáveis ligadas por ponteiro; ligação condicional

O des do tcllib rodava a 1×. Dois motivos.

### O proc quente era recusado

`des::block` faz `if {$mode == 1} { upvar $iv ivec }` e, depois do laço,
`if {$mode == 1} { set ivec ... }`. A análise não é sensível a caminho:
no segundo `if` vê um caminho sem o link e recusava ("used before
variable/global/upvar links it").

Agora o acesso compila com uma checagem em tempo de execução (`unlinked`
na análise; `if (!v<i>)` no `LinkC`). Sem link, a variável é uma local
não definida, porque um tjit::proc não guarda cópia local de uma variável
ligada: leitura dá o erro do Tcl ("can't read"), `info exists` dá 0,
`unset -nocomplain` não faz nada. Escrita é erro (`TJIT UNLINKED`),
a única divergência, e só no caminho que o Tcl trataria como local
comum. Nas chamadas com espelhamento (`eval $script` espelha todos os
locais), um link não ligado fica de fora em tempo de execução (`_nk`
conta os ligados). `array ... $nome` num link exige link garantido
(`NeedLinked`), porque o nome do link é o argumento.

Levantamento do tcllib: 3467 → 3469 procs compilam (des::block e
map::slippy::tile::valid), nenhum erro de compilador.

### Cada acesso resolvia o nome

Com o proc compilado, ficou mais lento (104 ms contra 72): o laço lê
`$spfunction1..8` (`variable`) 128 vezes por bloco, e cada leitura era
`Tcl_ObjGetVar2` com o nome absoluto: analisar o nome, achar o namespace,
procurar na tabela (`TclGetNamespaceForQualName`, `ObjFindNamespaceVar`,
`CreateHashEntry` no topo do perfil). O Tcl interpretado liga a local
compilada ao `Var*` uma vez.

Agora o mesmo, por stubs internos estáveis em 9.0 e 9.1 (e exportados):
`TclObjLookupVar` (230) resolve o nome no primeiro acesso, `TclPtrGetVar`
(252) e `TclPtrSetVar` (253) leem e escrevem pelo ponteiro (com traces,
erros e mensagens do Tcl), `TclCleanupVar` (176) solta. O `Var*` fica em
`vp<i>`, ao lado do nome em `v<i>`.

- **Vida**: como o `upvar` do Tcl, o link segura uma referência
  (`refCount` do `VarInHash`, se a variável está numa tabela; uma local
  de frame vive mais que a chamada). Liberada na saída do proc e quando a
  local é ligada de novo (`upvar` num laço). Uma variável apagada (`unset`)
  continua sendo a mesma para quem a recria pelo nome, e um namespace
  apagado deixa o `Var` marcado como morto, como com `upvar`.
- **Só escalares**: `get`, `set`, `append`, `lappend`; elementos de array
  e o resto (`incr`, `exists`, `unset`) seguem pelo nome. Um nome de
  elemento (`a(x)`) ou a falta dos stubs (backend jitc, ligado direto à
  libtcl) marcam `JT_BYNAME` e tudo vai pelo nome.
- O layout de `Var`/`VarInHash` (`flags`, `refCount` logo depois do
  `Var`) e `VAR_IN_HASHTABLE = 0x4` são os mesmos em 9.0 e 9.1.

### Efeito

des 1,0× → **2,0×**; sha256 3,5× → 5,4× e aes 2,5× → 3,0×, que também
leem tabelas de namespace no laço.

### Achado de passagem

`namespace delete` de um namespace com dois `tjit::proc`s do mesmo módulo
derrubava o tclsh: o trace de remoção do primeiro invalida o módulo, e o
`Install` recriava o stub do segundo dentro do namespace que estava
morrendo. Durante a destruição `namespace exists` já dá 0; o `Install`
agora não faz nada nesse caso (o trace do próprio proc o tira do registro).

## 32. Especialização por tipos dos argumentos (inline nível B, parte 1)

O nível B do §7 tinha duas partes: especializar pelos tipos do ponto de
chamada e inline no IR. A primeira é a que rende: um proc sem dicas recebe
`Tcl_Obj*`, e a chamada a partir de código tipado empacota o inteiro
(`Tcl_NewWideIntObj`) para o callee convertê-lo de volta (`num`). Num laço
de 3 milhões de chamadas a `sq {x}`: 203 ms, contra 9,7 ms com `x:int`.

### Variantes

- `Specialize` (análise, em cada `call` do módulo): argumentos de tipo
  `int`/`double` **sem texto** (calculados, não literais) para parâmetros
  declarados `obj` (sem dica) pedem a variante `fq%int,obj,...`, com esses
  parâmetros tipados. Variádicos ficam de fora; parâmetros não passados
  (default) continuam `obj`.
- O valor é o mesmo que o Tcl passaria: um número calculado tem como
  string a forma canônica (`Tcl_NewWideIntObj`/`Tcl_NewDoubleObj`).
  Literais guardam o texto (`007`, `0x10`) e por isso não especializam.
- `module` analisa as variantes com o módulo: as que as chamadas pediram
  entram na próxima volta do ponto fixo (com `retTypes` próprio; até lá a
  chamada vê `none`, como uma recursão ainda sem tipo). O `P` da variante
  é o do proc com outra assinatura, `idx` novo e `variant` = nome; o
  `fq` continua o do proc (mensagens, `errorInfo`).
- Uma variante que não compila (por exemplo `incr` numa variável `double`,
  que sem tipo seria checado em tempo de execução) levanta `TJIT
  VARIANT` (`Variant` em volta do `once`, `MErr` nas checagens finais);
  `module` a marca como ruim e refaz a análise, com as chamadas indo ao
  proc. No máximo 4 variantes por proc.
- Codegen: as variantes entram em `procs` (de `info vP`) e geram só a
  função C tipada, sem a porta Tcl (`entry`). `-inline`/`-noinline` valem
  para elas (a assinatura é copiada). `tjit::report` mostra a chamada com o
  nome do proc.

### Efeito

`sq` sem dicas: 203 ms → 9,2 ms. tcllib sem anotações: aes 3,0× → 3,9×,
uuencode 1,4× → 2,0×; todos os resultados idênticos. Compilando cada
namespace do tcllib como um módulo (como o benchmark), saem 137 variantes,
sem C inválido nem erro do compilador.

O inline no IR (a outra parte do nível B: constfold através da fronteira)
continua para o futuro; o MIR já faz inline das funções C pequenas, agora
tipadas.

## 33. O tipo bytes

`x:bytes` era reservado. Agora é um `obj` (`vtype`) cuja visão indexada é
o byte array, não o array Unicode:

- **Entrada**: o prólogo da função tipada chama `jt_isbytes`
  (`Tcl_GetBytesFromObj`, slot 649 em 9.0 e 9.1); um valor com caractere
  acima de `\xFF` dá o erro do próprio Tcl (o texto mudou na 9.1).
- **Visão**: as locais `bytesv` (parâmetros `bytes`) no `ucache` declaram
  `const unsigned char *v<i>u` e se renovam com `JT_BFRESH` (pode falhar:
  `goto E_out`), com o mesmo bit `d` e as mesmas regras de invalidação do
  `JT_UFRESH` (atribuição, chamadas ao Tcl, `Hz`/`RefreshFor`).
- **Consumidores**: `Uni k v 1` devolve a visão de bytes a quem a aceita:
  `string index` (o byte como `char`, igual ao valor do Tcl), `string
  range` (`jt_brange`, `Tcl_NewByteArrayObj`) e `string length`. Os
  outros (`string first`, classes) leem o Unicode, o que troca a
  representação do valor; marcam `d = 1` para a visão de bytes se
  refazer.
- Retorno `bytes`: um `obj`.

Achado no caminho: `string length` lia o cache direto com `JT_UFRESH`;
numa variável `bytes` gravava o ponteiro Unicode na visão de bytes (só
aparecia sem chamada ao Tcl entre o `length` e o `index`). Agora passa
pelo `Uni`; teste `bytes-1.3`.

Medido (contar um byte em 1 MB binário): `bytes` 4,7 ms, `string` 7,6 ms
(mais a conversão para Unicode, 4 bytes por caractere), proc 279 ms.

## 34. dict for, dict map, dict incr/lappend/append

### Iteração

O Tcl compila `dict for` e `dict map` em `dictFirst %t` / `dictNext %t`
(empilham valor, chave e "acabou"), com o estado num temporário `%t`
liberado por `unsetScalar` no fim e no tratador de erro do catch que
envolve o laço. `dict map` junta o resultado com `dictSet` num segundo
temporário, que já existia.

- Análise: o temporário vira `obj` e entra em `iters`.
- Codegen: `v<t>` guarda uma referência ao dict iterado (como o Tcl, que
  segura o dict no objeto do iterador), `ds<t>` é um `Tcl_DictSearch` no
  frame da função C, `Tcl_DictObjFirst/Next` empilham valor e chave com
  referências próprias. `unsetScalar` de um `iters` faz
  `Tcl_DictObjDone` e solta o dict; a saída da função também, para um
  `return` de dentro do laço.
- Mudar a variável durante o laço não afeta a iteração: o dict iterado é
  compartilhado (a referência do iterador), e `dict set` copia.
- `rt_tcl.h` agora traz `Tcl_Dict` e `Tcl_DictSearch`, extraídos do
  `<tcl.h>` pelo gerador (mesmo layout em 9.0 e 9.1).

### Atualização de variável

`dictIncrImm`, `dictLappend` e `dictAppend` (nome literal, quantidade
literal, um valor) viram `jt_dict_incr/lappend/append(interp, &v, chave,
...)`: o dict da variável é alterado no lugar se só ela o referencia
(senão é copiado), e uma variável não definida vira um dict novo. Os
erros (valor que não é dict, entrada que não é inteiro ou lista) deixam a
variável como estava e dão a mensagem do Tcl. `dict incr` além de 64
bits é o erro de overflow de sempre.

As formas que o Tcl não compila (`dict incr d k $n`, `dict lappend d k a
b`) chegam como comando (`invokeStk`/`invokeReplace`): o `FrameCheck`
agora aceita `dict incr/lappend/append/unset/set` com nome literal, e a
variável é espelhada.

### Achado no caminho

O `invokeReplace` (despacho de ensemble, `dict lappend d l a b` vira
`::tcl::dict::lappend`) nunca espelhava variáveis; até aqui era seguro
porque o `FrameCheck` recusava esses subcomandos. Agora espelha só os
nomes dos subcomandos que recebem variáveis (`dict incr/lappend/append/
unset/set`, `binary scan`), para não transformar em `obj` uma local cujo
nome coincida com uma palavra literal de outro comando.

Levantamento do tcllib: 3469 → 3474 procs compilam, nenhum erro de
compilador.


## 35. return -code / -level

`return -code C -level L` (com C e L literais) e os códigos que ele produz
passam a atravessar as chamadas diretas entre tjit::procs como no Tcl.

### Semântica que se imita

- `TclProcessReturn`: `-code return` vira `-code ok` com um nível a mais;
  com nível > 0 o comando dá `TCL_RETURN` e guarda código e nível no
  interp.
- Epílogo do proc (`InterpProcNR2`): `TCL_RETURN` perde um nível
  (`TclUpdateReturnInfo`; no nível 0 vira o próprio código); `break` e
  `continue` que escapam do corpo viram o erro `invoked "break" outside of
  a loop` (`TCL RESULT UNEXPECTED`); códigos próprios (5, 7...) passam.
- No bytecode de quem chama, `break`/`continue` vindos de um comando
  saem do laço mais interno (faixa `loop`); um `catch` pega tudo.

### Análise

Cada proc ganha `exits`: os pares `{código nível}` que quem a chama pode
receber além de ok/erro (nível 0: o próprio código; > 0: `TCL_RETURN`
com tantos níveis restantes). Vêm do `returnImm` fora de catch
(`{C L-1}`) e das chamadas diretas a procs com `exits` (um nível a
menos; `{0 0}` vira um retorno normal com o resultado no interp, logo o
tipo de retorno inclui `obj`). O `Module` itera também sobre `exitsOf`
até o ponto fixo; níveis só diminuem, então termina.

Na chamada direta (`abn`): dentro de catch, o código vai para o
tratador; fora, para a saída. `break`/`continue` em nível 0 numa chamada
dentro de laço é recusado (seria preciso pular para o alvo do laço com a
pilha ajustada).

### Codegen

- `jt_return_imm(interp, valor, opções, C, L)` monta as opções e chama
  `Tcl_SetReturnOptions`, devolvendo o código do comando `return`.
- Fora de catch, o código passa por `jt_callcode` (o epílogo do proc:
  um nível a menos; break/continue viram erro). Ok: o resultado do interp
  vai para `*rv` e sai por `Q_ok`; erro: `E_out`; outro código: `X_out`
  (`_jtx`), que limpa e devolve o código.
- O wrapper de entrada devolve o código da função C em vez de trocar
  tudo por `TCL_ERROR`.
- Comandos chamados pelo Tcl (escapes) continuam convertendo códigos
  diferentes de ok/erro em erro (`jt_badcode`).

Levantamento do tcllib: 3474 → 3501 procs compilam (96,9%), nenhum erro
de compilador.

## 36. switch com padrões escapados; upvar com nome só repassado

### switch

O Tcl não compila `switch` cujos padrões têm escapes (`"\{"`, `"\t"`):
o comando vira `invokeStk` e os corpos ficam como texto. Em vez de
chamar o `switch` do Tcl (os corpos precisariam das variáveis num frame
e `return`/`break` dentro deles virariam códigos), o `frontend::load`
reescreve o texto do comando como `if/elseif` antes de pedir o
bytecode, e repete até não sobrar nenhum (switch aninhados):

- forma aceita: `switch ?-exact|-glob|-regexp? ?-nocase? ?--? valor {padrão corpo ...}`,
  com a lista entre chaves; o valor é uma palavra (`$v`, `[cmd]`,
  `$a(i)`, literal);
- cada padrão vira `[string equal ?-nocase? $v P]`, `[string match
  ?-nocase? P $v]` ou `[regexp ?-nocase? -- P $v]`, com P citado por
  `list`; `-` junta condições com `||`; `default` só como último padrão
  vira `else`;
- valor que não é leitura simples de variável vai antes para a local
  `__jt_switch` (avaliado uma vez, como no switch);
- o resultado do `if` é o do corpo escolhido, ou "" — o mesmo do switch,
  também dentro de `[...]`.

Ficam recusadas a forma com padrões em palavras separadas, `-matchvar`
e `-indexvar`. Os números de linha de erros dentro desses corpos se
referem ao texto reescrito.

### upvar $nome v

`upvar $nome v` (nível ou nome calculado) também não é compilado pelo
Tcl, e se `v` só aparece como nome passado a comandos (`cmd v`), ele nem
é local compilada: o `upvar` sumia e o comando escrevia num frame
temporário (bug antigo; o json do tcllib, com `parseObjectMembers`
compilada, devolvia objetos vazios). O frontend agora acrescenta uma
local sintética para cada nome literal desses `upvar`; o link e o
espelhamento (`_ln`) passam a existir.

Levantamento do tcllib: 3501 → 3525 procs compilam (97,6%), nenhum erro
de compilador.

## 37. tailcall

O Tcl compila `tailcall cmd args` em `tailcall n` (palavras "tailcall",
cmd, args) e, no 9.1, com `{*}`, em `tailcallList` (uma lista
`{namespace cmd args}`); no 9.0 a forma com `{*}` chega como
`invokeExpanded` com a palavra "tailcall". Semântica: o proc termina e o
comando, resolvido no namespace do proc, roda no frame de quem chamou,
com o resultado e o código dele.

### Para si mesmo: laço

`tailcall` da própria proc (mesmo índice, mesma variante) vira um salto
para `T_top`, antes das cópias dos parâmetros: os argumentos novos vão
para `p<k>` (os `obj` com referência própria em `_tco<k>`, solta no
salto seguinte e na saída), e o "frame" é zerado como numa chamada nova
— os `obj` soltos, `v<i>_ok` dos numéricos anuláveis, caches Unicode
sujos, contadores de foreach, arrays locais e links recriados. Um laço
de cauda tipado vira um `goto` sem nenhuma chamada (1M iterações:
2,7 ms; interpretado, 1,1 s).

### Para outros: adiado, com trampolim

Qualquer outro `tailcall` guarda as palavras em `jt_tail_cmd` (estático
do módulo; comando resolvido no namespace do proc com `Tcl_FindCommand`,
procs do módulo pelo nome qualificado) e a função retorna `JT_TAILPEND`
pela saída `X_out`. Quem resolve é `jt_tramp`, gerado por módulo:

- procs do módulo (o `objProc` do comando é o `JTC<i>` do módulo) rodam
  em laço pelo `JTB<i>` (a entrada sem o tratamento de `JT_TAILPEND`):
  uma cadeia `even`/`odd` de qualquer tamanho não cresce nem a pilha C
  nem o aninhamento do Tcl;
- outro comando: vindo do Tcl, `Tcl_NREvalObj` depois que o comando
  retorna (o wrapper das procs com tailcall é um comando NR:
  `Tcl_NRCreateCommand(JTC<i>, JTN<i>)` pelo `jtmir::bind`, e `JTC<i>`
  chama `Tcl_NRCallObjProc`); numa chamada direta, na hora, com
  `Tcl_EvalObjv`.

A chamada direta (C) a uma proc que pode terminar em tailcall trata
`JT_TAILPEND` rodando o trampolim ali e convertendo o resultado do interp
para o tipo de retorno do alvo.

Como nenhum tjit::proc tem frame, rodar o comando "no frame de quem
chamou" é só não empilhar nada: `tailcall uplevel 1 ...` e `tailcall set
x 1` se comportam como no Tcl, e as locais não são espelhadas (já não
existem no Tcl nesse ponto).

### Limites

- `tailcall` dentro de catch/try é recusado.
- No backend jitc, o `bind` é do jitc (sem NR, e o endereço do comando
  não bate com o da função vista no módulo): a cadeia entre procs fica
  limitada pelo aninhamento do Tcl (~1000).
- `jitc` (C23) reserva `defer`: o parâmetro de `jt_tailcall` não pode ter
  esse nome.

## 38. tjit::memtime

`time` com alocações, em `native/jtmir.c` (`jtmir::memtime`, com
`interp alias` para `tjit::memtime`: sem frame próprio, o script roda no
frame de quem chama, como no `time`).

- Alocador de threads do Tcl: `Tcl_GetMemoryInfo` dá, por cache de thread
  e por bucket, `numRemoves` (blocos entregues), `numInserts` (devolvidos)
  e `totalAssigned` (bytes vivos no bucket, líquido). Somam-se os buckets
  do cache da thread atual (`thread%p` de `Tcl_GetCurrentThread`).
  Os `Tcl_Obj` vêm de outro cache (`TclThreadAllocObj`) e não entram.
- A função não passa pelo stub table (o stub dá panic: "Cannot call
  Tcl_GetMemoryInfo from stubbed extension"): o símbolo é buscado no
  processo com `dlsym(RTLD_DEFAULT)`. Sem ele (Tcl sem o alocador de
  threads, Windows) só o tempo é dado.
- glibc: `mallinfo2().uordblks` antes e depois, para os blocos acima de
  16 KB, que o Tcl pede direto ao malloc.

## 39. errorInfo como o do Tcl

Antes, um erro saindo de um tjit::proc só acrescentava `(tjit::proc
"nome")`; os escapes acrescentavam as palavras já avaliadas (`invoked from
within "inner 1"`, do `Tcl_EvalObjv`). Agora o errorInfo é o do bytecode:

- Cada saída de erro dentro de um comando do corpo é um rótulo do
  comando, `<saída>_k<cmd>` (`label` usa `curCmd`, o comando mais interno
  em volta do pc). Lá: a mensagem (para `E_ovf` etc.), depois
  `_jtl = jt_logcmd(interp, texto, bytes, linha)` e o salto para a saída
  (`E_out` ou o tratador do catch: o errorInfo de um erro pego também tem
  o comando, como no Tcl). Nenhum custo no caminho sem erro: só rótulos a
  mais no fim da função.
- `jt_logcmd` chama o `Tcl_LogCommandInfo` público ("while executing" na
  primeira vez, "invoked from within" depois; respeita
  `ERR_ALREADY_LOGGED`; corta em 150 caracteres). A linha é contada pelo
  Tcl a partir de um script feito de linha-1 quebras de linha + o
  comando, sem guardar o corpo inteiro no módulo.
- `E_out` acrescenta `(procedure "nome" line N)` (o epílogo do proc do
  Tcl). O nome é o qualificado, sem o `::` inicial para procs globais: a
  função C não sabe como foi chamada.
- Os escapes passam `TCL_EVAL_NOERR` ao `Tcl_EvalObjv` (`jt_escape`,
  `jt_here_run`): as palavras não são registradas, e o comando de origem
  é registrado pelo rótulo, como faz o bytecode (que invoca com o mesmo
  flag).

Limite: o jit não consegue limpar `ERR_ALREADY_LOGGED` (interno) depois de
registrar, como o bytecode faz; só importa quando um erro chega com o
flag ligado (`return -code error -errorinfo ...`).

## 40. perf map

`tjit::configure -perfmap 1` (ou `JT_PERFMAP=1`) abre `/tmp/perf-PID.map`
(`jtmir::perfmap`), e o `GenSized` do jtmir escreve uma linha por função
gerada: início, tamanho e nome. O tamanho é quanto o ponteiro livre do
code holder do MIR andou (`_MIR_get_new_code_addr(ctx, 0)` depois do
`MIR_gen` menos `machine_code`). O nome vem de `jtmir::compile -names`
(`JT<i>` → nome qualificado ou da variante, `JTC/JTN/JTB<i>` → "nome
(entry)"). Com a geração preguiçosa, cada função entra no mapa na primeira
chamada. DWARF para gdb (o MIR não gera) fica de fora.

## 41. Outras plataformas

CI (`platforms.yml`): Tcl 9.0.4 compilado da fonte em aarch64 Linux,
macOS arm64 (`macos-latest`) e x86_64 (`macos-15-intel`) e Windows x86_64
(MinGW-w64 no MSYS2). Todas as suítes passam.

- `rt_tcl.h` e `rt_syms.h` são regenerados no primeiro build de um checkout
  (`native/gen.stamp`) com o compilador e o include do Tcl instalado: os
  tipos (`Tcl_Size`, `size_t`) mudam no Windows (LLP64). O cabeçalho
  guarda só `major.minor` da versão, para o arquivo versionado não mudar a
  cada patch. O gerador ignora avisos no stderr (o `cc1` do MinGW avisa).
- `jtmir.c`: `open_memstream` não existe no Windows (`MemOpen`/`MemClose`
  com `tmpfile`); sem perf map nem `dlsym` lá (`tjit::memtime` só dá o
  tempo). Link sem `-ldl -lpthread` no MinGW.
- O thunk de geração preguiçosa do MIR (`_MIR_get_wrapper`) dá instrução
  ilegal no Windows: lá as funções são geradas na compilação do módulo
  (`lazy = 0`).
- `tools/smoke.tcl`: o backend por estágios (C puro, chamada ao Tcl,
  geração preguiçosa, helper do runtime, tjit::proc), cada um impresso
  antes de rodar — numa plataforma nova, o estágio onde cai.

## 42. Instalação e release

- `Makefile` no topo: `make` (backend), `make test`, `make install`,
  `make uninstall`, `make dist`. O destino padrão é `tjit<versão>`
  na primeira entrada do `auto_path` do Tcl escolhido (`TCLSH`) que fica
  sob o `libdir` dele (`tools/pkgdir.tcl`): é um pacote binário, e o
  `package require` acha pacotes num subdiretório de uma entrada do
  `auto_path` (no Fedora, `/usr/lib64/tcl9.0`; num Tcl compilado da fonte,
  `PREFIX/lib/tcl9.0`). `PKGDIR` e `DESTDIR` mudam isso.
- O pacote instalado são os `.tcl`, `rt.h`, `rt_tcl.h` (gerado para a
  plataforma) e a `libjtmir`; nada mais do repositório é usado em tempo
  de execução. (O `rt_impl.c` ia junto para o backend jitc, até o §56.)
- `release.yml`: num tag `vX.Y`, o pacote é compilado com o Tcl 9.0.4 (só
  cabeçalhos e stubs: o binário serve a qualquer Tcl 9) nas cinco
  plataformas, passa pelo `tools/smoke.tcl`, e vira um `.tar.gz` (zip no
  Windows) com o diretório `tjit<versão>`, pronto para ir num
  diretório do `auto_path`. O release leva esses pacotes, o código-fonte
  e a seção da versão do `NEWS.md`.

## 43. Trabalhos futuros

Deixados para depois da 0.1, por ordem de impacto:

1. Inteiros além de 64 bits: hoje erro de overflow onde o Tcl promove para
   bignum; impede md5, sha1 e crc32 do tcllib. Um caminho lento com
   `mp_int` (via Tcl_Obj) quando a operação transborda.
2. ~~`dict update` / `dict with`~~ (§50).
3. As 77 recusas do tcllib (2,1%): `vwait`/`trace` em locais (32),
   `info args/body/default/vars` (16), variáveis ligadas usadas antes do
   link ou com operações que não são escalares (17).
4. errorInfo: o nome da proc sai qualificado (o Tcl usa o nome da
   chamada); a primeira chamada, que compila o módulo (`Trigger` com
   `tailcall`), acrescenta um `invoked from within`.
5. Build MSVC no Windows, DWARF para gdb, cadeias de tailcall sem limite
   no backend jitc (o `bind` dele não é NR).
6. Expressões regulares compiladas: csv e json gastam o tempo no motor de
   regex do Tcl.

## 44. FFI: funções C de outras bibliotecas (fase 1)

`tjit::ffi::lib NOME CAMINHOS` carrega uma biblioteca (`jtmir::dlopen`:
`dlopen`, ou `LoadLibrary` no Windows; o handle é um inteiro).
`tjit::ffi::func LIB CNOME|{CNOME TCLNOME} PARAMS ?RET?` declara uma função
(`lib/ffi.tcl`): pega o endereço (`jtmir::dlsym`), dá a ela um id e um
símbolo `jtf_<id>`, e registra em `byName` o nome qualificado do comando e
`::tjit::ffi::f<id>`.

- **Chamada direta.** O `resolve` da análise olha `byName` antes do
  registro de procs: o comando vira `{ffi id}`. A análise tipa os
  argumentos pela declaração (inteiros: `needNum`, double recusado; string,
  bytes e ponteiros: `needStr`), põe o resultado na pilha (`int`, `double`,
  `obj`, ou `obj text ""` para void) e trata as saídas: o argumento tem de
  ser o nome literal de uma local (não ligada); a local vira `obj`
  atribuída. O codegen (`FfiC`) converte: inteiros com checagem de faixa
  portátil (`(Tcl_WideInt)(T)v != v`, e `v < 0` para sem sinal: sem
  constantes de largura por plataforma), `Tcl_GetStringFromObj`,
  `Tcl_GetBytesFromObj`, `jt_ffi_ptr`; saídas num temporário do tipo C
  (`&_fo<j>`), postas na local com `JT_OSET` depois da chamada; um
  resultado sem sinal acima de `INT64_MAX` é `E_ovf`. O módulo ganha os
  protótipos `extern RET jtf_<id>(...)` das funções que usa.
- **O comando Tcl** é um `tjit::proc` gerado, com os parâmetros tipados pela
  declaração (`int`, `double`, `string`, `bytes`; ponteiros sem tipo) e o
  corpo `::tjit::ffi::f<id> $a $b ...`: a entrada converte, o corpo é a
  chamada direta. Saídas: `upvar 1 $nome __out_nome`, a chamada com uma
  local temporária, depois a atribuição pelo link.
- **Ligação.** `jtmir::compile -externs {jtf_<id> endereço ...}`: o
  `Resolve` do MIR procura ali depois da tabela fixa. Os endereços mudam a
  cada processo: a chave do cache leva as declarações sem eles
  (`ffi::Signature`), e o MIR do cache é ligado com os endereços atuais.
- **Ponteiros** são `0xADDR^TAG` (como no pacote cffi): `pointer.TAG`
  confere a tag; `pointer` aceita qualquer um e `NULL`. Sem registro de
  ponteiros válidos nesta fase.
- **jitc**: o módulo que chama funções C é recusado (a ligação dos
  símbolos é do jtmir).

SQLite (`bench/sqlite.tcl`, 200 mil linhas em memória, transação): insert
243 ms contra 520 ms do pacote sqlite3 (2,1x), select 115 contra 268 ms
(2,3x); o que sobra é o próprio SQLite.

Fases seguintes: structs (declaradas em C, layout pelo c2mir), arrays,
buffers de saída, callbacks (trampolins em C gerados), variádicas,
registro de ponteiros.

## 45. FFI fases 2 e 3: registro de ponteiros, inout, arrays, buffers, structs, callbacks, variádicas

Tudo no mesmo caminho da fase 1: a declaração (`lib/ffi.tcl`) descreve cada
parâmetro (`kind`, `dir` in/out/inout, `len`/`lenidx`, `elem`, `sname`,
`cbname`, `dispose`, `nullok`); a análise tipa e exige nomes literais de
locais para saídas (inout: uma local compilada, que já tem valor); o
`FfiC` gera a chamada em estágios — valores (boxing, que não falha),
escalares, depois arrays/buffers/structs (os tamanhos podem ser outros
argumentos), a chamada, as saídas nas locais, os frees — e toda conversão
que falha vai a um rótulo da própria chamada (`if (0) { _ffN: frees; goto
E_out; }`), que libera o que já foi alocado.

- **Registro de ponteiros** (`rt_impl.c`): endereço → tag, com mutex.
  Ponteiros com tag que funções C devolvem (resultado, saída, campo de
  struct, argumento de callback) são registrados; `pointer.TAG` exige
  registrado com a tag (`NULL` só com `:nullok`); `:dispose` desregistra
  depois da chamada. Custo: um `Tcl_ObjType` próprio (`tjit::ffi::pointer`)
  guarda endereço, tag e a **geração** do registro em que o valor foi
  validado; a geração só muda quando algo é desregistrado, então o handle
  de um laço não é procurado de novo. Com isso o SQLite ficou mais rápido
  que na fase 1 (sem texto formatado/lido por chamada): insert 2,5x e
  select 4,3x o pacote sqlite3.
- **Arrays** `T[]`/`T[LEN]` (números, strings, ponteiros) e **buffers**
  `bytes[LEN]` usam helpers genéricos por código de elemento
  (`JT_E_I8`…`JT_E_PTR`): `jt_ffi_arr_in/out`, `jt_ffi_buf/bufobj`. O
  tamanho de saída é o valor do parâmetro de tamanho depois da chamada
  (`compress(dst, &dlen, ...)`), limitado ao alocado.
- **Structs**: o layout é calculado em Tcl pelas regras C (alinhamento
  natural; `long` pelo `wordSize`, ponteiros 8) e registrado no runtime
  (`::jtmir::ffistruct define`), que converte dict ↔ memória por
  descritor. O módulo que usa a struct ganha `typedef struct jts_NAME
  {...}` (para resultado por valor e o protótipo) e uma asserção estática
  `sizeof == tamanho calculado`: se o layout divergir do compilador C, o
  módulo não compila.
- **Callbacks**: `tjit::ffi::callback` declara o tipo; o valor é um prefixo de
  comando. `::tjit::ffi::CallbackAddr` compila (uma vez por tipo e
  comando) uma função C com a assinatura do callback — o endereço do
  interp e o comando estão no código — que monta os argumentos,
  `jt_cb_invoke` (`Tcl_EvalObjv` global) e converte o resultado; o
  endereço vem de `jtmir::addr`. Um erro no comando é guardado na thread
  (`jt_cb_fail`), o C recebe o valor padrão, e a chamada da função C
  levanta o erro ao voltar (`jt_cb_pending`).
- **Variádicas**: `...` no fim. No código compilado, pares `tipo valor`
  com o tipo literal, passados com as promoções do C. Pelo Tcl, o comando
  (`VCall`, com `tailcall` para o `upvar` das saídas achar quem chamou)
  compila um `tjit::proc` por combinação de tipos.

Testes portáveis (`tests/ffi.test`): libc e libm (`div` por valor,
`frexp`, `memcpy` com arrays e structs, `qsort` com callback e erro no
callback, `snprintf`), zlib (`compress`/`uncompress` com inout) e SQLite
(registro, dispose, `sqlite3_exec` com arrays de strings).

## 46. FFI: bit fields, unions, arrays de structs, structs por valor, callbacks diretos

- **Bit fields** (`nome:tipo:BITS`, tipo inteiro): o layout é calculado em
  Tcl (`::tjit::ffi::Layout`) pelas regras da plataforma. System V (gcc,
  clang em Linux/macOS): um campo de tipo de `s` bytes fica na unidade de
  `s` bytes que contém sua posição, ou começa a próxima se não couber;
  largura 0 alinha à unidade. MSVC (Windows, e o gcc do MinGW, que usa
  `-mms-bitfields`): campos seguidos do mesmo tamanho dividem uma unidade
  enquanto couberem; tipo de outro tamanho fecha a unidade, e largura 0
  depois de um bit field a fecha e alinha o campo seguinte ao tamanho do
  seu tipo (`int :0` → 4).
  O descritor do runtime ganhou `shift` e `width` por campo (8 itens por
  campo em `::jtmir::ffistruct define`); `jt_ffi_bitset/bitget` leem a
  unidade, mascaram, estendem o sinal e checam a faixa (alvos
  little-endian).
- **O c2mir erra bit fields**: `struct { unsigned a:3; int b:5; unsigned
  char c:2; unsigned long long d:40; short e; }` dá 8 bytes no c2mir e 16
  no gcc (o `e` sobrepõe o `d`). Como quem compila a biblioteca é o
  compilador C de verdade, o C gerado não declara os bit fields: a struct
  vira os outros membros mais arrays de bytes (`unsigned char _bfN[k]`)
  nos offsets calculados (`BitDecl`), com o mesmo tamanho e a mesma classe
  de ABI (bytes de inteiros são INTEGER, como os bit fields). O c2mir
  também não aceita `_Alignas` e ignora `aligned`; quando o alinhamento
  dos bit fields passa o dos outros membros, o tipo vira `union { struct
  {...} _m; long long _al; }` (ou `double`/`float` se os primeiros bytes
  forem de ponto flutuante, para não mudar a classe do primeiro eightbyte).
- **Unions** (`tjit::ffi::union`, tipo `union.NOME`): todos os campos no
  offset 0, no mesmo registro das structs com `isunion`. `get` lê todos os
  campos dos mesmos bytes; por isso `string` é recusada (lixo seria
  desreferenciado) e ponteiros não são registrados (`reg` 0 descendo pelo
  `jt_ffi_sget`).
- **Arrays de structs**: campos `struct.X[N]` (lista de dicts) e
  parâmetros `struct.X[]`, `struct.X[LEN]:out|inout` (`jt_ffi_sarr_in/out`,
  pelo nome da struct em vez do código de elemento).
- **Structs por valor como parâmetro** (`:byval`): o mesmo `jt_ffi_struct_new`
  de sempre, passado como `*(jts_X *)p`; o protótipo declara `jts_X`, e o
  c2mir/MIR aplica a ABI (registros SSE/INTEGER no System V, HFA no arm64,
  por referência a uma cópia no Win64). Testado com 16 bytes de doubles,
  `int`+`char`, `int`+`float`+`double` e 32 bytes (memória), e com o
  `cabs` da libm (`_cabs` no msvcrt).
- **Callbacks diretos**: cada `tjit::proc` sem `tailcall`, sem `args` e
  sem `upvar`/`uplevel` no chamador (`FrameRel`; o callback roda no nível
  #0) ganha `JTX<i>`, a função tipada exportada. `CallbackAddr`, quando o
  comando é uma palavra que resolve (no namespace global) para um
  `tjit::proc` cujos parâmetros recebem os argumentos como o Tcl os
  passaria (`int` só de inteiro, `double` de inteiro ou double, sem tipo
  de qualquer um; `bool`/`char` vão pelo Tcl), compila (ou recompila) o
  módulo e pede `jtmir::cmdsym fq JTX<i>`: o `objProc` e o `clientData`
  atuais do comando e o endereço de `JTX<i>`, e a unidade MIR fica
  carregada para sempre. O trampolim chama `JTX<i>` com os números C
  diretamente quando `jt_cb_direct` vê o comando ainda com aquele
  `objProc`/`clientData` (a unidade nunca é liberada, então os endereços
  não são reaproveitados); senão vai pelo Tcl. O resultado passa pela
  mesma conversão do caminho Tcl (com atalho para número → número).
  Redefinir o proc troca o `objProc`: o trampolim velho cai no caminho
  Tcl, e o próximo `CallbackAddr` compila um novo.
- O caminho Tcl dos callbacks (`jt_cb_invoke`) deixou de duplicar a lista
  do comando a cada chamada: as palavras vão num vetor na pilha.

Medidas (x86-64): 1.000.000 callbacks `int64 (int64, int64)` num `fold`
em C: `tjit::proc` direto 16 ms, `tjit::proc` pelo Tcl 430 ms, proc Tcl
330 ms (era 800 ms antes do `jt_cb_invoke` novo). Função SQL
(`bench/sqlfunc.tcl`, 200.000 linhas): `tjit::proc` 87 ms, proc Tcl
227 ms, `db function` do pacote sqlite3 211 ms; a consulta sozinha leva
17 ms, e o resto é dos três objetos Tcl por chamada (`ctx`, a lista
`argv` e o ponteiro dela; o `TclFreeObj` do Tcl do Fedora faz um
`CreateHashEntry` por objeto).

Os testes (`ffi-5.x`) compilam `tests/ffitest.c` com o compilador C da
máquina (`cc`, `gcc` ou `clang`; sem compilador, pulados): o layout de
referência é o dele.

## 47. `binary scan` nativo

`binary scan $d FMT v1 v2 ...` com os nomes das variáveis literais não
passa mais por um quadro Tcl. Há dois caminhos:

- **Genérico** (formato calculado em tempo de execução): `jt_binscan`
  (runtime) implementa o `binary scan` do Tcl 9 inteiro (todos os
  especificadores, contagens, `*`, `@`, `x`/`X`, `u` sem sinal, erros com a
  mesma mensagem do Tcl, apontando o espaço antes do especificador ruim) e
  devolve os valores; o C os grava nos locais, como as formas de valor do
  `regexp` (§VForm, `vform binscan`). A contagem do resultado é a do Tcl:
  o scan para no primeiro campo para o qual faltam bytes.
- **Tipado** (`BinTyped`, formato conhecido na compilação): o formato é
  um literal ou um `strcat` de literais e leituras de locais
  (`"@${pos}cu"`, `"x${n}Iu"`; o prepasso `BinFmts` reconhece o padrão nas
  instruções). A análise decodifica os campos e o C lê os bytes direto do
  byte array para os locais, já no tipo: os numéricos de um valor só
  (`c s S t i I n w W m`, com `u` exceto nos de 64 bits) viram `int`,
  `f r R d q Q` viram `double`, `a A C` viram `obj`; `x X @` só movem a
  posição. Os locais destino mantêm o tipo `int`/`double` (sem `Tcl_Obj`
  por campo). Um `@$pos` com `pos` inteiro vira posição C; com `pos`
  string, `jt_bs_count` exige um decimal simples (senão erro
  `TJIT BINARYPOS`: o Tcl leria o resto como mais formato). Numéricos com
  contagem (listas), `b B h H`, mais campos que variáveis, ou um destino
  que é o próprio dado ou a variável da posição: caminho genérico.

Antes, cada `binary scan` espelhava as variáveis num quadro descartável.
Laço de 100.000 `binary scan $d @${p}cu b` (bench1 `scanloop`):
interpretado ~28 ms, tjit antes 54 ms, agora ~0,3 ms. É o que destrava
parsers binários (o leitor de `.class`/`.jar`).

## 48. Variáveis passadas por referência entre `tjit::proc`s

O padrão `proc p {name} { upvar 1 $name v; ... }` chamado de outro
`tjit::proc` era recusado (§FrameRel: quem chama não tem quadro Tcl). Agora,
quando quem chama e quem é chamado estão no mesmo módulo, a chamada é
direta em C e a variável vai **por referência**:

- O prepasso `RefParams` acha, por proc, os parâmetros usados só como alvo
  de `upvar 1 $param v` (também `upvar` com nível calculado igual a 1 via
  `upvarStk`). Desqualificam: `uplevel`, `tailcall`, nomes calculados,
  escrita no próprio parâmetro, `foreach` sobre ele, `dict with`.
- Na chamada (`RefArgs`), cada argumento numa posição dessas é
  classificado: local (passa o endereço do slot C, `JtRef.slot`), variável
  ligada, array local ou nome qualificado (passa o nome, `JtRef.name`).
  Nome calculado ou elemento de array é erro de compilação. O vetor
  `JtRef _jrf[np]` vai em `jt_refs` (estático por módulo) logo antes da
  chamada; o chamado o pega no prólogo (`_jtrf = jt_refs; jt_refs = NULL`).
- No chamado, o link guarda o slot marcado (`JT_CREF`, ponteiro +2) em
  `vp<v>`; todos os acessos por `vp` (`jt_tv_pget/pset/pincr/pexists/
  punset/plappendlist/pdict`) tratam o caso. Array através de CREF é erro
  (`TJIT REFARRAY`: no chamador é um escalar).
- Quando o chamado precisa de uma variável Tcl de verdade (passa o link
  por nome a um comando, espelhamento, `array`), o valor é despejado numa
  variável temporária `::tjit::la::<seq>_ref` e lido de volta depois
  (`jt_cref_spill/unspill`).
- No chamador, o local passado vira `obj` e anulável, e `info exists`
  depois da chamada é verificado (o chamado pode ter dado `unset`).

Laço de 100.000 chamadas `bump x` com `upvar 1 $n v; incr v` (bench1
`upvloop`): interpretado ~101 ms, antes recusado, agora ~16 ms.

## 49. Arrays locais nativos

Um array local era um array Tcl privado por chamada (variável
`::tjit::la::<seq>`). Agora, se o array nunca é passado por nome (a um
comando, a um proc que o liga), nunca é usado inteiro como escalar, e só
usa os subcomandos `size exists names get set unset` de `array`, ele vira
uma tabela de hash da chamada (`na<v>`, `NativeArrays`/`NArrC`/`NArrCmdC`):

- `Tcl_InitObjHashTable`: o mesmo hash e a mesma ordem de iteração dos
  arrays do Tcl, então `array names`/`array get` saem na mesma ordem.
- Chave inteira (`set a($i)` com `i` int) é procurada com um `Tcl_Obj`
  na pilha (`JtIKey`, refCount 2), sem alocar.
- `array names -exact|-glob|-regexp`, `array get` com padrão, `array set`,
  `array unset` com padrão, `array exists`, `array size` nativos.
- Erros iguais aos do Tcl: os casos de erro são reproduzidos em arrays de
  rascunho (`::tjit::la::E`, vazio, e `::tjit::la::N`, inexistente) e a
  mensagem é renomeada para o local (`jt_tv_fixerr`); erros de argumento
  vêm do `::tcl::array::*` de verdade sobre `::tjit::la::N`.

Laço de 200.000 `incr cnt($k)` (bench1 `arrloop`): interpretado ~290 ms,
antes 340–480 ms, agora ~212 ms; com chaves inteiras pequenas, 2,3x o
interpretado.

## 50. As operações de dict que faltavam

- **`dict unset`** (`dictUnset`): no local, `jt_dict_opv(JT_DICT_UNSET)`;
  em variável não definida começa de um dict vazio, e um `dict unset` que
  falha (chave intermediária inexistente) a deixa não definida, como o Tcl.
- **`dict merge`** (`verifyDict` + o laço `dictFirst/dictSet` que o Tcl
  já compila): só faltava o `verifyDict` (`Tcl_DictObjSize`).
- **`dict filter`** por `key`/`value`: forma de valor, chamada sem quadro.
  `dict filter ... script` e `dict for/map/update/with` chamados como
  comando (palavras não literais) espelham todos os locais.
- **`dict set/unset/incr/lappend/append` em variável ligada** (`upvar`,
  `global`, `variable`, referência do §48): `jt_tv_pdict`. Lê o valor da
  variável sem tomar referência, então quando não está compartilhado é
  alterado no lugar e gravado de volta (`TclPtrSetVar` com o mesmo objeto),
  como o Tcl: um laço de `dict lappend` num `upvar` é linear, e traces de
  escrita disparam a cada operação.
- **`dict update`** (`dictUpdateStart/End`, `DictUpdateC`): nativo. A
  lista de chaves fica na pilha durante o corpo; o início grava os locais
  destino (não definidos para chave ausente, `jt_dict_upd_get`), o fim
  devolve os valores (`jt_dict_upd_put`; variável não definida remove a
  chave; dict não definido no fim: nada). A variável do dict pode ser
  ligada; os destinos são locais.
- **`dict with`** (`dictExpand`, `dictRecombineImm`, `DictWithC`): as
  chaves viram variáveis com nomes de tempo de execução. Cada chave é
  comparada (`jt_name_index`) com os nomes dos locais conhecidos na
  compilação: casou, grava o local (ou pelo link; array local: o erro do
  Tcl). Não casou: nome qualificado (`::x`) é gravado como está; senão vai
  para `_jtdyn` se o proc usa nomes calculados (só eles poderiam vê-la),
  senão é descartado (nada no proc a enxerga, e a recombinação mantém a
  chave como estava). A recombinação faz o inverso
  (`jt_dw_begin/put/end`; com caminho, a sub-dict é copiada e regravada com
  `Tcl_DictObjPutKeyList`, que invalida as representações de texto da
  cadeia). Como qualquer local nomeado pode ser gravado, todos viram `obj`
  no proc. `dict with` sobre variável com nome na pilha (`::g`, `a(x)`:
  `dictRecombineStk`) usa o helper Tcl `::tjit::rt::dictWithFinish` com os
  locais espelhados.
- **`break`/`continue` no corpo de `dict update`/`dict with`** dentro de
  um laço: o Tcl compila o corpo num catch e re-lança o código com
  `returnStk` (`-code 3/4 -level 0`). A análise agora dá ao `returnStk`
  os alvos break/continue do laço mais interno (range `loop` do bytecode)
  como sucessores, com a pilha desempilhada até a profundidade do início
  do laço (o Tcl desempilha; o C solta o excedente); dentro de um catch,
  vai para o tratador com `_jtcode` 3/4. Para isso a propagação de estados
  ganhou pilha por sucessor (`sstacks`).

Duas correções que vieram junto:

- Chamadas com todos os locais espelhados (nomes calculados) perdiam as
  variáveis quando o comando terminava com erro: o lambda agora captura o
  código, guarda as variáveis em `::tjit::rt::mirrorOut` e re-lança; o C
  as grava de volta antes de ir ao tratador de erro (`jt_mirror_out`), como
  o caminho com espelhamento por nome já fazia.
- `incr` num local `obj` alocava sempre um objeto novo; agora altera no
  lugar quando não compartilhado (e sem visão unicode/bytes em cache), como
  o Tcl. Um laço com locais `obj` (que `dict with`/`dict update` forçam)
  caiu de 53 ms para 19 ms (interpretado 19 ms).

Medidas (100.000–200.000 iterações): `dict update` num laço 81 ms
(interpretado 115 ms); `dict with` num laço 72 ms (interpretado 79 ms;
com os dois helpers Tcl espelhados, a primeira versão levava 3960 ms);
`dict incr`/`dict lappend` num `upvar` empatam com o interpretado.

No levantamento do tcllib (§43), as recusas caíram de 144 para 77 em
3611 procs, sem regressões e sem erro no C gerado; as recusas de dict
(`dict set` em variável ligada, `dict append` em variável, `dict merge`)
sumiram.

## 51. Buffers sem cópia e `tjit::net::fd`

- **`bytes[LEN]:out` sem cópia**: antes, o buffer era um `Tcl_Alloc`
  zerado, e depois do C o resultado era copiado para um byte array novo
  (`Tcl_NewByteArrayObj`). Agora o buffer já é o byte array
  (`jt_ffi_bufnew`: `Tcl_NewByteArrayObj(NULL, n)`, o C escreve em
  `Tcl_GetBytesFromObj`), cortado no comprimento com
  `Tcl_SetByteArrayLength` (que não realoca ao encolher) e entregue à
  variável (`jt_ffi_buftake`). Exceção: se sobrar mais da metade e mais de
  4 KB, copia para um objeto do tamanho certo, para um resultado pequeno
  não segurar um buffer grande. O buffer só é zerado quando nenhum
  comprimento o corta (o tamanho é `LEN` fixo ou um parâmetro só de
  entrada): senão os bytes não escritos nunca aparecem. A entrada `bytes`
  já passava o ponteiro do próprio byte array.
- **`retlen`** (anotação de `bytes[LEN]:out`): o comprimento é o
  resultado inteiro da função (`_fr`), como `recv`/`read` devolvem;
  negativo dá buffer vazio. Exige resultado inteiro.
- **`tjit::net::fd canal ?read|write?`** (`::jtmir::chanfd`):
  `Tcl_GetChannelHandle` do canal. Esvazia a saída bufferizada do Tcl
  antes; entrada já lida adiantado pelo Tcl seria pulada pelo C, então é
  erro (`TJIT NET BUFFERED`).

Com isso `send`/`recv` movem dados entre o socket e byte arrays do Tcl sem
cópia em espaço de usuário, e `sendfile`/`splice` sem passar pelo
processo. Medida: 655 MB em blocos de 32 KB por um socket local, de um
`tjit::proc`: `send`/`recv` 0,36 s, `puts`/`read` nos canais Tcl 1,65 s.

## 52. `tjit::jit`: compilar procs que já existem

Oficializa o que `bench/tcllib.tcl` (`jitize`) e o levantamento já faziam:

- Coleta: namespace (recursivo, exceto `::tjit`, `::jtmir`, `::jitc`,
  `::tcl`, `::oo`; `-norecurse` só o próprio), nome ou padrão glob no
  namespace de quem chama, ou `-package PKG`: as procs que existem depois
  do `package require` e não existiam antes. Procs que já são
  `tjit::proc` (no registro) ficam de fora.
- Definição: `info args`/`info default`/`info body`, e `Define` no próprio
  namespace (a resolução de comandos não muda) com `-module jit:NS`: um
  módulo próprio, para não misturar com `tjit::proc`s que o usuário já
  tenha no namespace (o módulo padrão deles é o namespace).
- Compilação imediata, com `-onfail error` forçado durante a chamada. Uma
  recusa que nomeia uma das procs convertidas (`tjit::proc FQ: ...`) a
  devolve à definição original (`proc`; o trace de comando a tira do
  registro) e o módulo é recompilado sem ela. Erro que não aponta uma proc
  convertida: o módulo inteiro volta a ser Tcl.
- Resultado: `compiled` e `refused` (proc → primeira linha do motivo).

Exemplo: `tjit::jit ::sha2` compila 33 das 35 procs (as duas restantes
usam `vwait`), mesmo resultado, `sha2::sha256 -hex` de 160 KB de 589 ms
para 290 ms.

## 53. Vetores tipados: `::tjit::data::vec`

Um array C de números de um tipo só, como valor Tcl. Motivação: um byte
array ou int array sem alocação por elemento, com acesso por índice e
iteração rápidos — a lista do Tcl tem um `Tcl_Obj` por elemento (~56 MB
para 1M inteiros) e cada mudança aloca.

- **Representação**: `Tcl_ObjType` "tjit.vec" (libjtmir, `rt_impl.c` sob
  `JT_AOT`), registrado com `Tcl_RegisterObjType`. `ptr1` aponta um
  `JtVec {len, cap, code, esize, data, elems}`; `code` são os códigos de
  elemento do FFI (`JT_E_I8`..`JT_E_I64`, `F32`, `F64`; sem `U64`, que não
  cabe em `Tcl_WideInt`). Os módulos acham o tipo pelo nome
  (`Tcl_GetObjType`, guardado em `jt_vectp` por módulo): os do backend
  jitc têm a própria cópia do runtime, e a identidade do tipo tem que ser
  a do registrado.
- **Lista abstrata** (Tcl 9, `TCL_OBJTYPE_V2`): `lengthProc`, `indexProc`,
  `sliceProc`, `reverseProc` e `getElementsProc`. `llength`, `lindex`,
  `foreach`, `lrange`, `lreverse` usam o array C sem converter;
  `getElementsProc` (lsort, `in`, ...) cria os objetos uma vez e os guarda
  em `elems`, solto a cada mudança. Sem `setElementProc`/`replaceProc`:
  `lappend`/`lset` viram lista comum. A string é a lista dos números
  (`Tcl_PrintDouble` para float/double); `setFromAny` lê uma lista de
  números (int64 se todos inteiros, senão double) e mantém a string como
  escrita.
- **Semântica de valor**: `set`/`push`/`fill`/`resize` mudam no lugar só
  quando a variável tem a única referência (`jt_vec_own`: senão
  `Tcl_DuplicateObj`), invalidando a string. Exceção pragmática: se a outra
  referência é o resultado do interpretador deixado pelo comando que criou
  o vetor (`set v [vec new ...]`, que no código compilado passa por
  `jt_escape`/`jt_call_ns`), ele é limpo (`Tcl_ResetResult`) — senão o
  primeiro `vec set` copiava o vetor inteiro.
- **Inteiros cortados** à largura do elemento, como C e `binary format`;
  double em vetor inteiro é erro com a mensagem e o errorCode do Tcl
  (`TCL VALUE INTEGER`).
- **Compilação**: `resolve` reconhece `::tjit::data::vec` (também
  importado: `namespace origin`) com subcomando literal `get`, `len`,
  `set`, `push` → `{vec SUB}`; `set`/`push` com nome qualificado ficam com o
  comando. Na análise, `get` empilha `num`, `len` `int`; `set`/`push`
  exigem nome literal de local (nome computado é erro de compilação) e
  tratam a variável como `dict set`: local vira obj (unalias, nullable),
  link vai por `jt_tv_pvec` (CREF incluído, no lugar quando só a variável
  tem a referência). O codegen (`VecC`) emite o acesso inline com as
  macros `JT_VEC_*` de `rt.h`: o MIR não faz inline de uma função desse
  tamanho, e a versão `static inline` custava 12 ns por `set` contra
  ~4 ns inline. O caminho lento (`jt_vec_opv`, `jt_vec_get`) cobre
  conversão de valor, vetor compartilhado, índice string (`end-1`, via
  `Tcl_GetIntForIndex`), fora do intervalo e crescimento. Um valor obj é
  convertido antes de mexer no vetor: pode ser o próprio vetor.
- **`foreach` compilado** sobre um vetor lê o array (`jt_vec_oset`) e
  reaproveita o objeto número da variável do laço quando não compartilhado
  (escreve `wideValue`/`doubleValue` direto; `Tcl_SetWideIntObj` passava
  por `Tcl_StoreInternalRep`, 30% do tempo). O tipo "int" não é registrado
  por nome no Tcl 9: os ponteiros vêm de objetos criados uma vez.
- **FFI**: `T[]` de entrada recebe `data` do vetor sem cópia quando o
  código do elemento é o mesmo e há elementos suficientes para `LEN`
  (`jt_ffi_vecdata`; `_fV` evita o `free`); `bytes` recebe a memória de
  qualquer vetor (`jt_ffi_bytes`). O wrapper interpretado do `func` deixou
  de tipar `bytes` (`:bytes` convertia o vetor para byte array na entrada).

Medidas (1M elementos, `tjit::proc`): preencher com `vec set` 18 ms contra
91 ms com `lappend`; soma por índice com `vec get` 5,8 ms; `foreach` 11,6 ms
(lista: 12,6 ms).

## 54. Offsets e escrita direta em vetores (`offset.P`, `:into`)

Para `send`/`recv` num buffer pré-alocado (um servidor que reaproveita o
mesmo buffer por conexão), faltavam duas coisas: escrever **dentro** de um
vetor existente (o `bytes[LEN]:out` sempre entrega um byte array novo) e
apontar para o meio dele.

- **`P:offset.ALVO`**: um parâmetro só do Tcl, que não vai ao C: um
  inteiro somado ao endereço do parâmetro ALVO (bytes para `bytes`,
  elementos para `T[]`). ALVO é uma entrada `bytes`, uma entrada `T[]`
  numérica ou um parâmetro `:into`; um offset por alvo. No codegen é
  convertido como um int (`_faJ`, em `conv1`) e não entra em `cargs`;
  `Proto` o omite. Na análise é exigido como número inteiro.
- **`:into`** (`bytes[LEN]` ou `T[LEN]` numérico): a variável (nome
  literal de local, como `out`, que precisa existir) tem um vetor; o C
  escreve na memória dele. `jt_ffi_into` (em `conv2`, sobre `&vN`)
  converte o valor (`jt_vec_of`), confere o tipo do elemento (para `T[]`;
  `bytes` aceita qualquer vetor, em bytes), confere `off + LEN` contra o
  tamanho *antes* de mexer, e então `jt_vec_own`: no lugar se a variável é
  a única dona, senão a variável ganha uma cópia, como `vec set`. Depois
  só `RefreshVar` (o objeto já é o da variável).
- **Entradas com tamanho**: `bytes[LEN]` sem `out` agora é uma entrada de
  pelo menos `LEN` bytes (antes era erro). Uma entrada `bytes` com offset
  ou com `LEN`, ou uma `T[]` com offset, passa por `jt_ffi_at`, que confere
  `off` e `off + LEN` contra o tamanho (`TJIT VEC RANGE`); `bytes` aceita
  vetor ou byte array, `T[]` com offset exige um vetor do tipo do elemento
  (uma lista de números é convertida). Sem isso um `send` com `n` maior
  que o buffer lia além do fim.
- **Wrapper interpretado**: o `upvar` + `__tmp_P` do `inout` deixaria o
  vetor com duas referências (a variável de quem chama e `__tmp_P`), e
  `jt_vec_own` copiaria a cada chamada. Para `:into` o wrapper esvazia a
  variável de quem chama durante a chamada (`set __out_P {}`) e a devolve
  depois, também em erro (`catch` + `return -options`). Com o `catch` o
  resultado deixa de ser tipado: o wrapper não declara tipo de retorno
  (`tjit::proc`s chamam a função C direto, não o wrapper).

Medida: 2000 `recv` de 1 byte num vetor de 16 MB, cada um no seu offset:
35–45 ms compilado, 140 ms pelo comando (com a alocação do vetor): sem
cópia por chamada.

## 55. Sockets sem declarações: `::tjit::net`

`offset.P`/`:into` (§54) resolvem o buffer, mas cada programa ainda
declarava `send`/`recv`, e a FFI não alcança o resto: o nome da biblioteca
e as assinaturas mudam por sistema (o `sendfile` do Linux, do macOS e do
FreeBSD são três), o `errno` não volta ao Tcl (`-1` não distingue `EAGAIN`
de `ECONNRESET`), e as flags são números que mudam por sistema
(`MSG_DONTWAIT`).

- **Comandos em C na libjtmir** (`rt_impl.c`, parte `JT_AOT`):
  `recv CHAN VAR OFF LEN ?-peek? ?-dontwait? ?-grow?`,
  `send CHAN DATA OFF LEN ?-dontwait?`, `sendall CHAN DATA ?OFF? ?LEN?`,
  `sendfile CHAN FILE OFF LEN`. Não procs sobre a FFI: uma proc que
  recebe o nome da variável precisaria de `upvar`, e o `:into` exige uma
  local; o custo de um comando (~100 ns) some perto da syscall.
- **CHAN**: canal Tcl (`Tcl_GetChannelHandle`, com as checagens do
  `tjit::net::fd`: saída bufferizada esvaziada, entrada lida adiantado é erro
  `TJIT NET BUFFERED`) ou fd inteiro. **Erros**: `Tcl_PosixError`
  (`POSIX EPIPE ...`), `EINTR` repetido, `EAGAIN` devolve `-1`;
  `MSG_NOSIGNAL` (ou `SO_NOSIGPIPE`) evita o `SIGPIPE`. `sendall` e
  `sendfile` esperam com `poll` num socket não bloqueante. `sendfile`
  aceita canal ou nome de arquivo (aberto e fechado na chamada), usa o
  offset explícito (a posição do arquivo não muda), e cai para
  `pread`+`send` onde não há `sendfile`.
- **Limite do buffer**: estrito por padrão (`OFF + LEN` além do vetor é
  `TJIT VEC RANGE`): sem alocação escondida, e o buffer é o limite de uma
  requisição. `-grow` (opcional) reserva dobrando a capacidade, zera um
  buraco entre o fim e `OFF`, e o comprimento passa a ser o fim do que
  chegou. Variável inexistente ou `""` vira um vetor `uint8` vazio (o `""`
  troca só a representação interna, então pode ser compartilhado).
  `recv` exige vetor de bytes (`uint8`/`int8`); `send` aceita qualquer
  vetor, em bytes, ou byte array.
- **No lugar**: o núcleo (`jt_net_recvv`) trabalha num slot que segura uma
  referência, via `jt_vec_own` (copia só se compartilhado). Pelo comando e
  por variáveis ligadas, o padrão de `jt_tv_pvec`: se só a variável segura
  o valor, opera nele sem a nossa referência, o que impede trocá-lo (por
  isso o `""` não é substituído, e sim convertido); depois
  `Tcl_ObjSetVar2` (traces disparam).
- **Compilado**: `resolve` reconhece os quatro comandos (por
  `namespace origin`; `NetForm`: número de argumentos certo, opções
  literais, e para `recv` nome de variável literal) → `{net SUB FLAGS}`;
  senão fica o comando, que reporta o erro. Offset e comprimento viram
  inteiros C (`jt_num_int`/`Tcl_GetWideIntFromObj`/coerção), sem objeto
  por chamada; o `sendall` sem comprimento passa `JT_NET_REST`. Para
  `recv` a análise trata a variável como o `vec set` (local vira obj,
  nullable; link via `NeedLinked`) e `NetC` emite
  `jt_net_recv(interp, &vN, ...)` (local) ou `jt_net_precv(... &vpN ...)`
  (link); os outros, `jt_net_send`/`sendall`/`sendfile`. Comando e código
  compilado usam as mesmas funções C, da libjtmir, chamadas pela tabela de
  símbolos como os outros helpers. (Enquanto havia o jitc, passavam por um
  ponteiro estático, porque o runtime colado no módulo não as tinha; §56.)

Medida: um `send` e um `recv` de 1 byte num socket local, 100.000 vezes:
1,78 s numa proc comum, 1,67 s num `tjit::proc` (~17 µs o par, quase tudo
syscall).

Windows (`ws2_32`, `SOCKET`, `TransmitFile`) fica para depois: os
comandos existem e dão erro.

## 56. Só o backend mir: remoção do jitc

O jitc (pacote de terceiros, libslimcc + MIR) começou como o único backend
e virou opcional no §19, quando a libjtmir passou a compilar o mesmo C mais
rápido, com menos memória e uma dependência só. Manter os dois custava em
cada recurso novo: o runtime existia em dois arranjos (compilado na
libjtmir, ou colado como texto em cada módulo, sem stubs internos), e
recursos que dependem da libjtmir (FFI, `tjit::net` compilado, cache de MIR
binário) tinham que ser recusados ou desviados no jitc.

O que saiu:

- `tjit::configure -backend` e `$JT_BACKEND`; `::tjit::backends`. O pacote
  carrega a libjtmir; sem ela (não compilada), `tjit::proc` define procs
  comuns, como antes (`::tjit::available`).
- Em `CompileModule`, o caminho `jitc::symbols`/`jitc::bind`; em
  `tjit::dump mir`, o `jitc::dump`; `RuntimeText` sem argumento (sempre
  `rt_tcl.h` + `rt.h`, ou `<tcl.h>` + `rt.h` se o cabeçalho mínimo é de
  outro Tcl major). A chave do cache não tem mais o backend (versão 2).
- `rt_impl.c` só é compilado dentro da libjtmir: sem o `#ifdef JT_AOT` em
  volta dos includes e do tipo `vec`/`tjit::net`, sem o ramo sem stubs
  (links por nome), e as funções do `tjit::net` chamadas direto pelo código
  compilado. `rt.h`: `JT_FN` é `extern` por padrão. `JT_AOT` continua: separa
  a libjtmir dos módulos (os estáticos por módulo: `jt_depth`, `jt_refs`,
  `jt_tail_cmd`). O `make install` não leva mais o `rt_impl.c`.
- `JT_LINT` compila o C gerado só no arranjo real (`rt_tcl.h` + `rt.h`);
  o arranjo "full" (`<tcl.h>` + `rt.h` + `rt_impl.c`) era o do jitc. O
  `rt_impl.c` continua com `-Wall -Wextra` no build da libjtmir.
- Testes e benchmarks: sem `JITC_PATH` no `auto_path`; a restrição
  `mirBackend` passou a ser `::tjit::available`; `bench/json.tcl` perdeu a
  comparação com `jitclib::json_check` (C do re2c compilado pelo jitc).

As seções anteriores que falam do jitc ficam como histórico.

## 57. Os comandos da FFI em `::tjit::ffi`

Com `::tjit::data::vec` e `::tjit::net`, o `::tjit` ficou com duas
famílias misturadas: as ferramentas do compilador (`proc`, `compile`,
`jit`, `dump`, `report`, `configure`, `cache`, `memtime`, `tcl`) e a FFI,
cujos nomes levavam um `c` para não colidir no `::tjit` (`clib`, `cfunc`,
`cstruct`, `cunion`, `ccallback`, mais `pointer`). Num namespace próprio o
prefixo sobra: `tjit::ffi::lib`, `func`, `struct`, `union`, `callback`,
`pointer`, exportados. Os procs internos da FFI já moravam em
`::tjit::ffi` e começam com maiúscula (`Type`, `Params`, `Layout`...), sem
colisão. O `chanfd` foi para `tjit::net::fd`, com os erros
`TJIT NET CHANNEL|BUFFERED|BACKEND`, como os dos outros comandos de rede.
Sem aliases: a biblioteca não tinha usuários com os nomes antigos. O
`memtime` ficou no `::tjit` (nome específico, ferramenta do compilador; o
`-perfmap` é estado, do `configure`). Nas seções anteriores os nomes foram
atualizados no texto.

## 58. Um servidor HTTP de exemplo, e o que ele expôs

(O exemplo foi movido para o projeto tfast, onde é `http/server.tcl`.)

`examples/httpd.tcl` (threads orientadas a eventos, buffer e offsets do
parse em vecs por conexão) foi medido com bombardier e expôs:

- **Valores em cache compartilhados entre threads.** `jt_empty()` e
  `jt_box_char()` devolviam objetos guardados em estáticos do runtime. Com
  o runtime numa só `libjtmir` (§56), eram os mesmos para todas as
  threads, e as contagens de referência corriam sem trava: memória
  corrompida sob carga com 2+ threads. Agora são `_Thread_local` (como
  `jt_cb_opts`). Estado global do runtime precisa ser imutável, travado
  (tabelas da FFI) ou por thread. Teste `threads-1.1`.
- **`clock milliseconds`/`microseconds` trocados** no `clockRead` (o
  operando do Tcl é 0 clicks, 1 micro, 2 milli, 3 seconds).
- **`vec bytes` compilado** (`jt_vec_bytes`, índices inteiros sem
  objeto), com intervalo como o `lrange`: extrair um campo do buffer.
- **Comparação num/int em linha**: `[vec get $b $i] == 10` chamava
  `jt_cmp_nn`; com os dois inteiros a comparação é feita ali.
- **`tjit::net::sendtimeout`**: `sendall` esperava sem limite por um
  cliente que não lê. O prazo é o `SO_SNDTIMEO` do socket, lido só no
  caminho lento (`jt_net_waitw`), sem mudar a chamada compilada.

Custos medidos (1 thread de trabalho): o laço de eventos do Tcl com
`recv`+`sendall` mínimos atende ~41k req/s (~24 µs por requisição); o
exemplo, ~20k. O resto é o parse byte a byte (`vec get`, ~15 ns por
byte com parâmetros tipados) e a montagem da requisição para a aplicação
(dict de cabeçalhos, strings). O servidor de socket do Tcl aceita uma
conexão por passada do laço: uma rajada de milhares de conexões novas sob
carga total leva segundos para entrar.

Depois, para reduzir o custo por requisição:

- **`vec find` / `vec search`** (`jt_vec_find`): `memchr` no primeiro
  byte e `memcmp` no resto; o parse acha o fim do cabeçalho, os espaços da
  linha de requisição, os fins de linha e os `:` sem laço de `vec get`.
  `search` só em vetores de bytes; `find` com um não inteiro num vetor
  inteiro dá -1 (nenhum elemento é igual).
- **Chamadas sem frame** (analyze `Frameless`): `escape` empurrava um
  frame do namespace da proc (`jt_call_ns`: `Tcl_FindNamespace`, push,
  `[here]`) para qualquer comando. Os que só usam os valores dos
  argumentos (lista em `Frameless`) vão pelo nome completo resolvido na
  compilação, direto (`jt_escape`); redefinir ou renomear `::list` vale
  (a chamada é pelo nome). Diferença: um comando de mesmo nome criado
  depois no namespace da proc (`::httpd::list`) só é visto quando ela é
  compilada de novo (o cache de compilação registra a ausência dele nas
  dependências); antes, a resolução era a cada chamada.
- **Variáveis de namespace resolvidas uma vez por thread** (`jt_tv_ref`):
  um nome absoluto (`variable`, `global`) nomeia a mesma variável de
  qualquer frame; o `Var *` fica numa tabela por thread, chaveada pelo
  objeto do nome (com uma referência nele, o endereço não é reusado), com
  uma referência na variável (o `refCount` que o upvar também usa, a
  entrada não some no unset). É procurado de novo se o intérprete for
  outro, se a variável virou link (`upvar` depois) ou se o namespace foi
  apagado (`VAR_DEAD_HASH`). Testes `link-9.1`, `link-9.2`.
- **Elemento de array por ponteiro** (`jt_tv_eget`/`jt_tv_eset`): o array
  da ligação fica em `vp`, como um escalar; o elemento é achado na
  tabela do array (layout de `VarInHash`/`TclVarHashTable` do Tcl 9) e lido
  ou escrito com `TclPtrGetVar`/`TclPtrSetVar`, que rodam os traces.
  Elemento novo, variável que não é array, link: pelo nome, como antes.

Resultado com 1 thread (núcleo fixo, 128 conexões): ~20k → ~22,8k req/s,
~25 → ~21,7 µs de CPU de usuário por requisição. O servidor mínimo gasta
~3,5 µs; o restante do exemplo se divide entre o esqueleto de
`readable` (~6 µs: buffers, prazos, `vec new` dos offsets), o parse
(~4), `respond` (~3) e a aplicação com cabeçalhos (~3,5). O kernel
(`send` no loopback, que já faz a recepção do cliente) e o notificador do
Tcl (`fstat` + `epoll_ctl` a cada evento, ~7% das amostras) ficam iguais.

## 59. A latência da primeira chamada e a compilação em camadas

**Achado (2026-12-15).** O primeiro pedido de cada thread do
`examples/httpd.tcl` leva ~0,4 s (0,17 s antes do endurecimento do §58),
mesmo com `tjit::compile` na partida. A causa é a geração preguiçosa do
MIR: `jtmir::compile` usa `-lazy 1` por padrão fora do Windows
(`native/jtmir.c`, `CompileCmd`), e `CompileModule` nunca passa
`-lazy 0`. `tjit::compile` só leva o módulo até o MIR; o código de
máquina de cada função C é gerado na sua primeira chamada (thunk de
`LazySized`). Isso contraria a promessa do `tjit::compile` ("pagar a
compilação na partida").

Medidas (1 thread, sem cache):

| | `tjit::compile` | 1º pedido | 2º pedido |
|---|---:|---:|---:|
| preguiçoso (hoje) | 116 ms | 394 ms | 1,6 ms |
| `-lazy 0` | 1052 ms | 2,7 ms | 0,8 ms |

O primeiro GET gera 16 das 81 funções do módulo, 264 KB de código; o
peso está em funções enormes (`Build` 84 KB, `readable` 75 KB; ~2,3 mil
linhas de C para ~200 de Tcl). O nível de otimização pouco muda: `-O1`
0,38 s, `-O0` 0,19 s (com vazão um pouco menor). O custo acompanha o
**tamanho** do código, inclusive o dos ramos que nunca rodam; gerar tudo
na partida custa mais no total (~1 s), por gerar também o que o caminho
quente não usa (websocket, spool, chunked).

**Plano, em ordem:**

1. **Separar os caminhos frios.** O codegen leva os blocos frios (ramos
   de erro, `error`/`return -code`, call-outs raros, casos raros de
   `switch`) para funções C separadas. Com a geração preguiçosa, uma
   função fria nunca chamada nunca é gerada: o caminho quente fica
   pequeno e a primeira chamada barata. Frio por heurística estática no
   início; por contadores depois (item 2). Não muda semântica.
2. **Camadas por contador.** Camada 0 é o proc Tcl interpretado (já
   existe: é o que `-onfail interp` instala). O stub conta chamadas e
   iterações de laço; passado um limite, compila (camada 1: MIR `-O1`,
   frios separados); o que continua quente pode ser recompilado em
   `-O2` (camada 2). Custo: o proc roda mais devagar enquanto
   interpretado, e o contador custa um incremento por chamada.
3. **Compilação em segundo plano.** Sem ela, o item 2 só muda o pico de
   lugar (para a chamada em que o contador estoura). Uma thread
   compiladora gera o código enquanto a thread da aplicação segue
   interpretando, e a troca é feita quando fica pronto. O código de
   máquina é só memória, mas o `jtmir` hoje é por thread (`ThreadState`,
   contexto MIR) e a troca do comando (`jtmir::bind`) é feita na própria
   thread: as duas coisas precisam mudar.
4. **Especulação guiada por perfil** (o JIT "de verdade"). A camada
   interpretada registra tipos e ramos observados; a otimizada
   especializa com guardas, e uma guarda que falha volta ao interpretador
   no meio do proc (desotimização, reconstruindo os locais). Hoje o tjit
   não especula (tipos inferidos estaticamente, sempre corretos), então
   não precisa de desotimização; acrescentá-la é a maior parte do
   trabalho de um JIT como o V8 ou o LuaJIT. Variante: JIT por traces
   (estilo LuaJIT), forte em laços numéricos. Só vale se aparecerem
   cargas em que a inferência estática deixa desempenho na mesa.

**Restrição do desenho atual.** A unidade de compilação é o módulo (os
procs de um módulo se chamam direto em C). Subir de camada por proc
obriga um proc compilado a chamar um vizinho ainda interpretado pelo
comando Tcl (mais lento, mas correto); quando o vizinho sobe, quem o
chama é religado ou recompilado, como o `Invalidate` já faz.

**Paliativos imediatos**, independentes do plano: `tjit::compile`
explícito gerar tudo na hora (com `-lazy` para o comportamento atual),
mantendo preguiçosa a compilação disparada pela primeira chamada; e, no
exemplo, dividir `Build` e `readable` em procs menores.

**Implementado (2026-12-16): itens 1 a 3.**

*1. Caminhos frios* (`codegen::Outline`, `-outline 1` por padrão). Feito
sobre o texto C de cada função: o laço do `proc1` marca o início de cada
pc (`\x01pc\x01`), e no fim o corpo é cortado nessas marcas. Uma região
é uma sequência de pcs inteiros `[a, e]` em que nenhum rótulo interno é
citado de fora (nem pelo epílogo: tratadores de `catch`); começa num
braço de desvio condicional (o pc seguinte a `jumpTrue`/`jumpFalse`, ou
um alvo que o pc anterior não alcança caindo, `jumpTable`). A função da
região recebe os parâmetros da função, o vetor `_jo` (os `Tcl_Obj*`,
compartilhados) e uma struct com os demais locais que cita, copiados na
entrada e de volta na saída (o pai não toma o endereço dos seus locais:
continuam em registradores). Cada rótulo de fora citado na região vira um
código de retorno, e o pai faz o `goto`; o 0 segue depois da chamada, que
é onde o código da região seguia. Os erros já registrados (`E_*_k`)
ficam no pai, sem registrar de novo. Recusa regiões com `return`,
`T_top` (tailcall de si mesmo). Regiões se aninham. Critério: *fria*
(só sai por erro e não cai no pc seguinte, ≥ 8 linhas de C), ou *braço*
(termina onde o código se junta de novo, ≥ 60 linhas) fora de laços.
Duas lições das medidas:

- O braço "resto da função" (`if {erro} {return ...}` seguido do resto)
  parecia frio pela estrutura e é o caminho quente; daí a exigência da
  junção.
- Braço dentro de laço custa uma chamada e cópias por iteração: o corpo
  inteiro do laço do `bench/json.tcl` separado dobrou o tempo da
  contagem (11 → 21 ms). Dentro de laços só saem regiões frias.

Efeito no httpd: −7% de instruções MIR geradas no primeiro pedido, sem
ganho de tempo. O primeiro pedido executa a maior parte do código das
funções enormes, e as funções que antes passavam de 8000 instruções
(geradas em `-O1`, ver `-big`) agora caem abaixo e vão para `-O2`.
Sem cache, o `Outline` soma ~0,3 s à compilação do módulo (Tcl); o
tempo de execução dos benchmarks não muda.

*2. Camadas por contador* (`-tierup N`, 0 por padrão). A primeira chamada
de um stub instala a camada 0: os procs Tcl que os `tjit::proc`
representam, com `::tjit::Count module;` na primeira linha do corpo (as
linhas dos erros não mudam). Cada chamada de qualquer proc do módulo
conta; no N-ésimo, `CompileModule`. Estados do módulo: `stubs`,
`counting`, `compiling`, `compiled`, `interp`. `tjit::compile` explícito
compila na hora. A camada 0 é Tcl puro: as anotações de tipo não são
impostas e as recusas do compilador só aparecem ao compilar (a suíte, em
`-tierup 3`, falha nesses pontos, como esperado). Os procs dos comandos
de funções C (`tjit::ffi::func`, marcados `native` no registro) não têm
forma Tcl: um módulo com algum deles compila sempre na hora.

*3. Compilação em segundo plano* (`-background 1`, 0 por padrão).
`jtmir::compile ... -async cmd` copia o código (C, ou MIR binário do
cache), os nomes e os externos como bytes e cria uma thread
(`AsyncWorker`) que roda `Compile` com um interpretador próprio, só para
as mensagens, e geração ansiosa (`-lazy 0`): nada fica para a primeira
chamada. A unidade pronta volta à thread dona por um evento
(`Tcl_ThreadQueueEvent`), que registra o handle e chama `{*}cmd ok handle
mir` (ou `error msg`). O contexto MIR é só dados e código de máquina, então
troca de thread sem cuidado especial. A tabela de níveis (`Level`) da
unidade é esquecida na thread compiladora: com tudo gerado, não volta a
ser lida. No Tcl, `CompileModule $m 1` faz a análise e o C na thread
chamadora (ou os lê do cache), instala a camada 0 (`compiling`) e
dispara a compilação. `AsyncDone` instala os comandos compilados, ou
descarta o resultado se o módulo mudou entretanto (contador `gen`,
incrementado por `Invalidate`). Se o MIR do cache não carrega, recompila
do C, ainda em segundo plano. Uma falha com `-onfail error` vai para o
tratador de erros de fundo (`bgerror`), e o módulo fica interpretado.

Medidas (httpd, 1 thread, primeiro pedido assim que a porta abre):
padrão 0,51–0,53 s; `JT_CONFIG="-background 1"` 5 ms (servido pela
camada 0; os comandos compilados entram ~1 s depois, sem pausa
perceptível). `JT_CONFIG` aplica opções do `tjit::configure` ao carregar
o pacote, em cada thread que o carrega.

**Limites.** A análise e a geração de C são Tcl e rodam na thread
chamadora (~2 s sem cache no httpd); só um acerto de cache as evita. O
programa precisa de um laço de eventos para receber o código compilado.
O item 4 (especulação com desotimização) segue como plano.

**Fase A: perfil (2026-12-16).** `tjit::configure -profile 1` gera
contadores no código compilado: um vetor estático `jt_prof` por módulo e
a função exportada `JTPROF`, ligada a `::tjit::prof::p<n>` ao instalar o
módulo. Os sites (`{fq pc kind base n}`) vão num comentário do C (`/*
profile sites: ... */`), então valem também para o C vindo do cache;
`-profile` entra na chave do cache. Tipos de site: `call` (entrada do
proc), `branch` (`jumpTrue`/`jumpFalse`: não tomado, tomado), e `conv`,
`cond`, `cmp`, `arg` (o que um `obj` continha ao ser convertido em
número, em booleano de condição, comparado, ou passado a parâmetro
tipado de chamada direta: inteiro, double, outro). `tjit::profile` mapeia
pc → linha. Ainda não contados: `jumpTable` (switch) e conversões
menos comuns (FFI, retorno de call-outs). Custo: 1,2–1,7× nos laços
numéricos mais apertados.

Uma armadilha: em Tcl 9 `Tcl_GetObjType("int")` devolve NULL (o tipo
inteiro não é registrado por nome); o tipo vem de um
`Tcl_NewWideIntObj(0)`.

Medida que orienta a fase C (`bench/tcllib.tcl`, procs sem anotação):
42 milhões de conversões `obj` → número, 99,9% de valores que já eram
inteiros (41,9 M `int`, 2,8 M `double`, 33 mil strings); comparações:
1,6 M `int`, 3,2 M `double`, 2,1 M outros. Ou seja, os valores são
monomórficos, e a especulação "é inteiro" quase nunca falharia; o ganho
estaria em não converter e, sobretudo, em não encaixotar o resultado de
volta num `Tcl_Obj` novo. `bench/numeric.tcl` (tudo tipado) e
`bench/json.tcl` (strings) não convertem nada: ali especular não daria
nada.


## 60. Records tipados: `::tjit::data::record`

`record Point {x:double y:double}` define um dict de campos fixos e
tipados, guardado num array C, e o tipo `Point` para assinaturas. Motivação:
`dict get $p x` numa `tjit::proc` é um call-out (`jt_escape` para
`::tcl::dict::get`) mais a conversão do objeto para número, ~125 ns; e a
medida do §59 mostra que os valores convertidos são quase sempre do mesmo
tipo. O código continua sendo o `dict` de sempre: o mesmo corpo roda num
proc comum.

- **Representação**: `Tcl_ObjType` "tjit.record" (`rt_impl.c`), `ptr1` →
  `JtRec {def, f[]}`, um slot de 8 bytes por campo: inteiro (`int`,
  `bool`), double ou `Tcl_Obj *` (`string`, `list`, `dict`, `obj` e record
  aninhado). Sem `setFromAny`: a conversão precisa da definição
  (`jt_rec_of(interp, o, def)`). A string é o dict dos campos na ordem
  declarada; um dict convertido mantém a string como escrita. Não há como
  o `dict` do Tcl ler o array direto (o dict não tem tipo abstrato, como a
  lista tem no `vec`): no código interpretado o record vira dict pela
  string, e o próximo acesso compilado converte de volta.
- **Definições** (`JtRecDef`): uma por assinatura (nome, campos, tipos,
  defaults, recursiva nos aninhados) no processo, sob mutex, nunca
  liberadas; a identidade é o endereço. Os módulos guardam a assinatura e
  resolvem em `jt_init` (`jt_rd[]`), o que vale para o MIR vindo do cache e
  para qualquer thread. O registro Tcl (`rec::records`) entra na chave do
  cache, como as declarações da FFI. Redefinir com outros campos refaz os
  records que contêm o redefinido e invalida os módulos que usam records.
- **Análise**: o atributo `rec` de um valor (parâmetro ou resultado
  declarado, `new`, `from`, campo record) e, por variável, o record de
  *todos* os valores que ela recebe, ou `*` (`curRec`, guardado entre as
  rodadas em `recTs`, como `localT`). Todo `SetVar` sem record dá `*`:
  espelhamento, `foreach`, by-ref, `dict with`. Assim `dict get $p x` tem
  tipo estático `double`. Um uso errado (campo inexistente, `dict unset`)
  fica em `recErrs` e só é erro no fim: numa rodada intermediária a
  variável ainda pode virar `*`.
- **Codegen** (`RecC`, `RecNewC`): `JT_REC(o, d)` compara tipo e definição
  e carrega o campo; `JT_REC_W` exige também `refCount == 1` e nenhuma
  string, senão `jt_rec_own` copia. A verificação é sempre feita em tempo
  de execução, porque qualquer comando do Tcl pode ter mudado a
  representação; se mudou, `jt_rec_of` converte de novo, e a análise
  garante que o conteúdo ainda é do record. Caminhos aninhados repetem isso
  por nível (cópia na escrita em cada um). Chave computada, `dict
  append`/`lappend` e caminho que entra num campo `dict` são uma chamada
  (`jt_rec_getk`, `jt_rec_opv`). O parâmetro é convertido no prólogo da
  função tipada, como `bytes`: vale para o Tcl, chamadas diretas, defaults,
  `tailcall` e callbacks.
- **Divergências do dict**, documentadas em `records.md`: campos tipados e
  fixos, e a ordem da string depois de uma mudança.
- **`NAME schema`**: a definição, `{campo tipo ?default?}` por campo na
  ordem declarada (o tipo de um campo record é o nome qualificado dele, o
  default como foi escrito), para código que trabalha a partir dela: o
  sjson deriva dela o template JSON de um record. `JtRecField` guarda o
  tipo declarado (`type`), então o comando responde da definição em C, como
  `fields`, sem passar pelo registro Tcl; o código gerado não lê
  `JtRecField`, e a chave do cache inclui o `rt.h`.

Uma armadilha: na primeira versão `curRec` não era guardado entre as
rodadas. O resultado era o mesmo, mas toda rodada "mudava" e o ponto fixo
ia até o limite de 50: 2111 rodadas no `httpd.tcl` (41 s) em vez de 76
(1,5 s). Nenhum teste de resultado pega isso; o `record-6.3` conta as
rodadas.

Medidas (`tjit::proc`, por iteração): ler e somar dois campos 6 ns (dict
compilado 255, Tcl 237); ler e escrever dois campos 8 ns (500, 430); criar
83 ns (264, 593). Criar ainda são duas alocações (`Tcl_Obj` e `JtRec`);
evitá-las quando o record não sai da função (análise de escape) fica para
depois, assim como campos de largura menor e a passagem de um record como
struct para a FFI.

## 61. Tcl 9.1 de novo

O CI testava o 9.1.0, mas o build falhava nele, e as
diferenças do bytecode passaram despercebidas. O que mudou:

- **`Tcl_GetString`** é só uma macro no 9.1 (`Tcl_GetStringFromObj(o,
  NULL)`), fora da tabela de stubs: o `gen_rt_tcl` não achava o protótipo.
  O código gerado chama `Tcl_GetStringFromObj` direto, que existe nas duas.
- **Re-raise de um erro capturado.** O 9.1 compila `dict merge`/`dict for`
  com o dict na pilha durante o `beginCatch`; o handler é `pushReturnOpts;
  pushResult; ...; returnStk`, e o `returnStk` nunca segue (a exceção
  capturada nunca tem código ok). A análise seguia para a instrução seguinte
  com a pilha do handler, um a mais que o caminho normal: "inconsistent
  stack depth at merge". No 9.0 a pilha estava vazia ali e as profundidades
  coincidiam por acaso. O valor de `pushReturnOpts` leva o atributo `opts`;
  um `returnStk` com ele não tem sucessor (análise) e não cai na próxima
  instrução (codegen, que vai a `E_out` se o impossível acontecer).
- **Faixa de loop em volta do re-raise.** Para um `break`/`continue`
  relançado chegar ao loop de fora, o 9.1 põe uma faixa de loop só sobre o
  `returnStk`. A profundidade do loop vinha da pilha no início da faixa, que
  aí inclui as opções e o valor que o próprio `returnStk` tira
  (`LoopDepth`: menos 2 quando a faixa começa nele).
- **`dictRemove` e `arithSeries`** (`dict remove`, `lseq`) rodam como os
  comandos, como `dictPut` (`Fallback`). `arithSeries` tem uma máscara de
  quais de from/to/step/count valem; há um comando por máscara
  (`::tjit::rt::arithSeriesN`), que remonta o `lseq`, com as mesmas
  mensagens de erro.
- **Testes**: os offsets do bytecode mudaram (o 9.1 usa só as formas de 4
  bytes), e o `tjit::profile` os mostra; os testes comparam sem eles. A
  mensagem e o errorCode do Tcl para `dict incr` de uma lista mudam entre
  9.0.0, 9.0.2, 9.0.4 e 9.1 (`record-3.6`).
