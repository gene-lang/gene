# Overview

`genex/cordis` runs plugins that provide and require typed services. It
activates them in dependency order, ties each side effect to its plugin so
retiring the plugin undoes it, and reloads changed plugins without losing the
previous state if the new one is rejected.

Add the dependency to the consumer's `package.gene`, then import the host API
from the library entry (module `cordis`). Plugins import `plugin_api`, a
separate module:

```gene
{^dependencies {^cordis (dep "genex/cordis" "0.1.0" ^path "<relative path to the package>")}}
```

```gene
(import RuntimeOptions LoaderOptions ReconcileMode default_plugin_invoker
        invocation_limits new_runtime ^from "." ^pkg "cordis")
(import PluginSpec Requirement ^from "./plugin_api" ^pkg "cordis")
```

The host builds a runtime with `runtime/new_runtime` (it takes
`model/RuntimeOptions`), opens a loader with `runtime/Runtime/loader` (it takes
`model/LoaderOptions`) and reconciles a manifest (this is `src/main.gene`,
run with `gene run cordis_demo` from the package directory):

```gene
(var runtime
  (new_runtime
    (RuntimeOptions ^logger (new_logger "app/cordis")
                    ^invoker (default_plugin_invoker)
                    ^default_limits (invocation_limits))))
(runtime .admit_service_key clock_key)
(var loader
  (runtime .loader
    (LoaderOptions ^plugin_root "plugins"
      ^shared ["src/plugin_api.gene" "src/demo_contract.gene"]
      ^max_namespaces [] ^default_limits nil ^reload_policy nil)))
(loader .reconcile
  {^format 1 ^entries [{^id "clock" ^plugin_id "core/clock"
                        ^module "clock.gene" ^config nil}]}
  ReconcileMode/staged)
(var clock (runtime/.root .require clock_key))
loader/.dispose
runtime/.close
```

`runtime/Loader/reconcile` takes the manifest and a `model/ReconcileMode`:
`incremental` applies each changed entry on its own, so one may settle as
failed while the rest stay live; `staged` publishes the whole composition or
none. A plugin file defines `plugin`, a `model/PluginSpec` with its
`id`, `requires`, `provides` and `activate`, and imports only
`plugin_api` and the modules named in `^shared`.

Optional adapters are separate modules: `include` (data-file composition),
`timer` (effect-owned timers), `actor` (a typed, bounded cross-lane service
handle) and `hmr.gene` (bounded file watching).

## Errors and limits

- Failures raise a `model/CordisError` subtype, such as
  `model/ServiceContractError` for a service key the runtime did not admit, or
  `model/CompositionError` when a manifest or plugin directory is rejected;
  `cause` holds the original.
- Calls run under `model/invocation_limits`: 64 MB and 2000 ms by default.
- `new_logger` names must be in the `app/*` namespace.
