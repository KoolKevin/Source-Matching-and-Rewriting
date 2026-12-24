# Cose da controllare

## File

- smr/Frontend
    - smr/Frontend/Source.hpp 
        - defines Source::MLIR.
    - smr/Frontend/Manager.cpp 
        - maps "mlir" → Source::MLIR.
- smr/Pat
- smr/Rewriter
- smr/Data

## Funzioni

`Manager::validateReplacement()` only requires that the replacement module contain at least one function (smr/Frontend/Manager.cpp:228-231).

The replacement is compiled to MLIR, and:

- **`Rewriter::replace()` selects a wrapper function matching the pattern’s argument types/name** (smr/Rewriter/Rewrite.hpp:88)
- injects any extra definitions/declarations into the input module (smr/Rewriter/Rewriter.cpp:114)
- and clones the wrapper body into the matched location (smr/Rewriter/Rewriter.cpp:269-280)

...


TODO: probabilmente questo non mi interessa ma prova a guardarci lo stesso

- There is also the raw .mlir input path (smr/Files.cpp:95, loadMlirFile), **which bypasses Manager::getFrontend()**, but no test exercises that through smr.

# Supporto per MLIR in SMR

## What exists in the code

### The MLIR language tag is recognized.

- smr/Frontend/Source.hpp defines Source::MLIR.
- smr/Frontend/Manager.cpp maps "mlir" → Source::MLIR.
- smr/Pat/Parser.cpp:250 
    - parses one language tag per rewrite, before the pattern block. 
    - There is no language tag on the replacement side, so the replacement is expected to be in the same language.


### The loading path skips external compilation/preprocessing for mlir (abbiamo già l'MLIR-IR da usare)

In smr/Files.cpp:196-256, when Lang == "mlir":

- it skips Front.compile("mlir", Pattern);
- it parses the pattern block directly with mlir::parseSourceString<mlir::ModuleOp>;
- it skips Front.preprocessPattern(...).

Data::getReplacement (smr/Data.cpp:38-97) does the same for the replacement block, lazily.

So the intended rule shape would be a standalone MLIR module/function on both sides, e.g.:

```
mlir {
  func.func @foo(...) {
    // pattern ops, including at least one op with a region
  }
} = {
  func.func @foo(...) {
    // replacement ops
  }
}
```

### The validation/matching is generic over mlir::FunctionOpInterface and MLIR operations.

**A pattern must have**:

- a function, with a non-empty body, 
- at least one operation with a region (an RDO),
- and regions with at most one block (smr/Frontend/Manager.cpp:266-280).

A replacement 

- must define a function (Manager.cpp:283-288), 
    - Rewrite::getReplacementFunc (smr/Rewriter/Rewrite.hpp:88-102) chooses the defined function whose argument types match the pattern function, preferring the same name .
    - TODO: (si possono definire più funzioni in un rewrite)?
- The replacement wrapper-function's body is cloned at the target, with wrapper arguments mapped to the matched input values (smr/Rewriter/Rewriter.cpp:159-280). 

### The compiled-PAT writer emits mlir { ... } syntax.

storeCompiledPatFile (smr/Files.cpp:49-80) prints patterns with an mlir { ... } tag and replacements as raw MLIR. 

Abbiamo anche supporto alla serializzazione

## Where it breaks

There is currently no frontend implementing `compiles(Source::MLIR)`:

- smr/Frontend/Manager.hpp registers only F18Frontend and CFrontend in Frontends.
    - F18Frontend::compiles accepts only F70/F90/F.
    - CFrontend::compiles accepts only C.
- Therefore Manager::getFrontend("mlir") logs "Can't get frontend for unsupported language: mlir" and returns nullptr (smr/Frontend/Manager.cpp:30-51).

```A quanto pare c'è anche un bug
two Manager::getFrontend() call sites dereference the result unconditionally:

- smr/Files.cpp:208: Front.getFrontend(Lang)->getOrLoadDialect(...) while loading a .pat.
- smr/Data.cpp:64: the same call while compiling a replacement.

So an mlir { ... } PAT rule will hit a null-pointer dereference at load time in the current code. 
```

### No mixed languages per rule

- The language tag covers both pattern and all replacement branches. 
- **Data** stores one `ReplacementLangs[pattern]`, and the parser has no grammar for = mlir { ... }. 
- So c { ... } = mlir { ... } is not supported.

### No templating layer

- A replacement cannot be an MLIR fragment with $x placeholders embedded in a C pattern; 
- it must be a valid standalone MLIR module with a wrapper function matching the pattern’s argument types.

### Very limited registered dialects.

- smr/main.cpp:32-35 loads only func and arith dialects by default (and enables unregistered dialects).
- The build links only MLIRIR, MLIRParser, MLIRTransforms, MLIRFuncDialect, MLIRArithDialect, plus CIR (CMakeLists.txt).
- **High-level dialects like linalg, scf, tensor, mhlo are not registered/linked out of the box.**

### No CIR ↔ higher-level-dialect bridge. 

The matched input values are bound directly as SSA values; there is no conversion to memrefs/tensors or shape/stride metadata. Likewise, replacing CIR with linalg/mhlo would produce IR that the existing cir-translate pipeline cannot consume.

### Pattern restrictions remain.

TODO: check if this is non-sense

CIR-specific handling in DDG/Match.hpp only recognizes cir.load, cir.store, cir.alloca, etc. Generic MLIR memory operations are only handled where ddg/yaml.hpp has config entries; e.g. fir and cir are configured, memref only minimally.


---

# Optimization directives

Optimization directives are SMR’s way of attaching MLIR/CIR transformation passes to a pattern replacement, or to the whole input program. 

They are written in square brackets after a rewrite block, or collected into reusable $name pipelines.

There are three scopes:

- $GLOBAL = [dce]                         // runs on every input module after rewriting
- $opts = [unroll(2), tiling, dce]        // named pipeline, reusable
- per-pattern optimizations 

```
c {
  /* pattern */
} [$opts]                                // runs on the replacement of this pattern
```

The order inside [...] is the pass order. Directives do not use a $; pipeline variable references and $GLOBAL do.

- The parser handles this in smr/Pat/Parser.cpp, 
- and optimization::Manager::run turns the list into an MLIR PassManager (smr/Optimization/Manager.cpp).


Two important details:

1. If a pattern has no explicit = { ... } replacement, **the replacement is a copy of the pattern itself**.
  - So `} [unroll(2)]` means “copy the matched code, optimize that copy, then replace the original match with it.” 

2. Per-pattern optimizations run on the compiled replacement before it is inserted, while $GLOBAL optimizations run on the whole input module after the rewrite stage (smr/main.cpp). 
  - This means that, e.g., fast_math can touch only the matched function and leave the rest of the file strict.

## The Optimization passes

The optimizations are **mostly custom SMR passes, not stock MLIR passes**

The custom implementations live in smr/Optimization/Transforms/ and smr/Optimization/Analysis/, and are registered as --smr-* passes for smr-opt:

- --smr-unroll, --smr-unroll-full
- --smr-tiling, --smr-vectorize, --smr-prefetch
- --smr-fusion, --smr-fission, --smr-licm
- --smr-cse, --smr-const-fold, --smr-const-prop, --smr-mem2reg
- --smr-fast-math, --smr-inline, --smr-dce
- plus the analysis/debug pass --smr-test-canonical-loops

They are written specifically around CIR operations and SMR’s assumptions — for example, they understand cir.for, loop IVs stored in cir.alloca slots, CIR cir.load/cir.store, CIR vector types, and the CanonicalLoop analysis. That is why .pat directives like unroll(2) or prefetch(4) do not map directly to upstream MLIR loop passes.

There are a few places where SMR wraps or delegates to MLIR/CIR infrastructure:

- dce: custom store-only-alloca elimination + MLIR’s standard canonicalizer + MLIR’s standard symbol DCE.
- canonicalize: delegates to CIR’s own cir-canonicalize and cir-simplify passes.
- inline: custom driver, but uses MLIR’s inlining machinery (mlir::inlineCall and DialectInlinerInterface).
- const_fold: uses MLIR’s OperationFolder plus a custom fallback for CIR add/sub/mul constants.

Everything else — unrolling, tiling, vectorization, fusion/fission, LICM, prefetching, fast-math rewriting, CSE, constant propagation, mem2reg — is hand-written SMR code.

Also, the PAT directive names are SMR’s own mapping in smr/Optimization/Manager.cpp and Optimization.hpp; only the listed directives are accepted, and the directive syntax is not the same as the smr-opt flag syntax (e.g. directive const_fold ↔ flag --smr-const-fold, directive unroll_full(8) ↔ flag --smr-unroll-full=max-trip-count=8).

## Esempi di Pattern Based Optimization: 

### Dot | test/Optimization/Inputs/dot.pat:

```
$GLOBAL = [dce]

$opts = [unroll(2), tiling, dce, canonicalize, vectorize]

c {
void dot(int n, double *x, double *y, double out)
{
  for (int i = 0; i < n; ++i) {
    out += x[i] * y[i];
  }
}
} [$opts]
```

There is no explicit replacement, so the matched loop is copied and then processed by:

1. unroll(2) — partially unroll by factor 2: a main loop with two body copies plus an epilogue.
2. tiling — no argument, so default tile size 32; strip-mines/tiles the loop.
3. dce — dead-code elimination on the replacement.
4. canonicalize — CIR canonicalization/simplification.
5. vectorize — default vectorization options (vf=8, ic=2, assume-no-alias=true).

Then the replacement is inserted, and after all rewrites finish, $GLOBAL = [dce] runs on the entire input module.

### fastmath | test/Optimization/Inputs/fast-math-flags.pat:

```
c {
double dot(double *x, double *y, int n) {
  double s = 0.0;
  for (int i = 0; i < n; ++i)
    s += x[i] * y[i];
  return s;
}
} [fast_math]
```

Again, the replacement is a copy of the pattern. fast_math runs on that replacement module before it is substituted into the input.

The pass:

- simplifies algebraic identities (x + 0, x * 1, x * 0, x - x, etc.),
- reassociates and folds constants,
- rewrites division by constants or loop-invariant values into reciprocal multiplication,
- simplifies NaN/Inf-style checks (x != x, isnan calls),
- contracts a * b + c into an FMA intrinsic where legal,
- **marks floating-point operations with fastmath_flags = [fast]**

`test/Optimization/fast-math-flags.c` is an e2e test 

- The dot function is the matched code, so its fmul and fadd get the fast-math flags. 
- The kahan function was never part of the replacement, so it stays strict. 
- NB: This is a key SMR benefit: fast-math semantics are applied only to the region you chose to rewrite.

The standalone test/Optimization/fastMath.c tests the same pass directly through smr-opt --smr-fast-math --smr-licm, checking the algebraic rewrites, reciprocal/FMA behavior, NaN comparison/call elimination, and LICM interaction.

## What each directive does

```
fai prima a guardare la sessione opencode, ma se la perdi ce l'hai anche qua sotto
```

The canonical-loop analysis in smr/Optimization/Analysis/CanonicalLoop.cpp underlies most loop directives. A supported loop is a cir.for whose induction variable is a private integer alloca with a positive constant step, direct iv < bound / iv <= bound condition, loop-invariant bound, no writes to the IV outside the step, and no early exits. test/Optimization/canonical-loops.c documents exactly what is accepted and rejected.

TODO: mega tabella da aggiustare

Directive	Arguments/defaults	What it does
unroll	factor, default 4	Partially unrolls innermost canonical loops: main loop with factor body copies, shifted IV offsets, plus an epilogue for leftovers. factor=1 is a no-op. Tests: unroll.mlir, dot.pat.
unroll_full	max trip count, default 32	Fully unrolls innermost canonical loops with a known constant trip count at most the limit, replacing the loop with one body copy per iteration and preserving the final IV value. Tests: unroll-full.c, unroll-full-pattern.c / unroll-full.pat.
tiling	tile size, default 32	Strip-mines innermost canonical loops into tiles, computing tile ends without overflow; also tiles eligible loop nests. size=1 is a no-op. Tests: tiling.mlir, pipeline.c.
vectorize	vf=N, ic=N, assume-no-alias=true|false; defaults vf=8, ic=2, assume-no-alias=true	Vectorizes canonical reduction and elementwise loops with SIMD width vf and interleave count ic. It can emit vector loads/stores/math and FMA intrinsics. vf must be a power of two at least 2; ic at least 1. Tests: vectorize.c, vectorize-options.c with vectorize-vf.pat, vectorize-alias.pat, vectorize-bad-vf.pat.
prefetch	distance in iterations, default 8	Adds cir.prefetch for loads whose address changes with the IV, at the address used distance iterations later. Loads depending on memory reads are guarded by the loop condition. Skips invariant loads, calls that cannot be repeated, possible trapping divisions, etc. Tests: prefetch.c, prefetch-pattern.c / prefetch.pat.
fusion	none	Fuses adjacent canonical loops running the same lower bound, upper bound, step, and comparison, placing the second body after the first in one loop. Rejects loops with different bounds/start/step or intervening statements. Test: fusion.c.
fission	none	Splits each statement of an innermost canonical loop body into its own loop. Shared computations/loads are recomputed; refuses cases where statements depend on a scalar written by another statement. Tests: fission.c, fission-pattern.c / fission.pat.
licm	pure=func names via licm(twice) / list	Hoists loop-invariant code out of cir.for/cir.dowhile: pure operations, non-volatile loads from private slots not written by the loop, and calls to functions named as pure. Avoids trapping integer div/rem, volatile loads, escaped/written slots, and loop-header ops. Tests: licm.c, licm-pattern.c / licm.pat, licm-call-pattern.c / licm-call.pat.
dce	none	Runs store-only alloca removal, MLIR canonicalization, and symbol DCE. Removes dead values and unused private functions; keeps calls, public functions, volatile slots, address-escaping slots, and parameter slots. For replacements, a store to a wrapper parameter is preserved because that is how the replacement writes back its result. Tests: dce.mlir, dce-global.c, dce-replacement.c / dce-write-param.pat.
canonicalize	none	Runs CIR’s cir-canonicalize and cir-simplify cleanups, e.g. empty scopes, constant-condition selects, ternary simplification. Does not transform loops. Test: canonicalize.mlir.
cse	none	Eliminates redundant memory-effect-free operations when an equivalent operation dominates them. Does not remove loads/stores or other side-effecting operations. Test: cse.mlir.
const_fold	none	Folds constant arithmetic expressions at compile time. Test: constFold.mlir.
const_prop	none	Replaces a load from a block-local address with a constant when a known constant store reaches it; nonconstant stores and impure operations invalidate the tracked value. Test: constProp.mlir.
mem2reg	none	Promotes block-local cir.allocas used only by loads/stores in the same block into SSA values, removing allocas, loads, and stores when safe. Test: mem2reg.mlir.
inline	none	Inlines calls to functions defined in the module, iterating to a fixed point for nested call chains; leaves declarations/external functions alone. Test: inline.mlir.
fast_math	options via pass only (fma, recip); directive takes no args	Algebraic simplification, reciprocal rewriting, NaN/Inf check removal, FMA contraction, and setting fastmath_flags = [fast] on FP operations. Tests: fastMath.c, fast-math-flags.c.