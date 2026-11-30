# ComputeHub Console

One React and TypeScript frontend hosts the project overview, the Interactive Demo and an optional local Live Console. The backend uses a simulated provider for instance effects.

## Start ComputeHub locally

From the checkout root, enter `console/` and use Node.js 24 and npm.

```sh
cd console
npm ci
npm run dev:demo
```

Open [Project Overview](http://127.0.0.1:5173/#home) and choose **Open Interactive Demo**.

## Manage infrastructure

Open **Dashboard** and use the quick actions. Form examples: [add a node](screenshots/en/add-node.png), [reserve resources](screenshots/en/reserve-resources.png), and [create an instance](screenshots/en/create-instance.png). The browser keeps management data in the current tab until reload or a confirmed management reset. Guided scenarios use a separate demonstration environment.

1. Choose **Add node**. Name it `review-node` and enter **16 vCPU**, **32 GiB RAM** and **512 GiB disk**. Review and confirm, then open the newly registered node.
2. Choose **Reserve resources**. Select `review-node` and enter **2 vCPU**, **4 GiB RAM** and **32 GiB disk**. Open **Reservations** to release it and view the released record. A standalone reservation holds resources. Creating an instance allocates its own resources.
3. Choose **Create instance**. Select `review-node` and use the editable **2 / 4 / 32** defaults. The form previews the remaining resources. The service checks availability again on submission.
4. Wait for **Instance created** before using **Start**, **Reboot**, **Stop** or **Delete**. The operation list continues observing accepted work when you change screens. Open **Operation details** for the chronology and HTTP/JSON. After automatic observation pauses, use **Check again** to resume it.
5. To restore the management environment, choose **Reset management data** and confirm. Scenario reset restores only the scenario environment. Confirmed notices appear in their related section. Pending and unresolved operations remain available when you navigate.

Dashboard figures describe allocations. CPU is shown in vCPU and memory and disk in GiB. One GiB equals 1024 MiB. Exact API values are available in technical details. Container memory limits are displayed in MiB. The scope indicator identifies loaded-record totals if a result is incomplete. Live starts read-only, and the interactive demo can perform all the steps above without a backend.

## Explore the engineering scenarios

[Getting Started](http://127.0.0.1:5173/#getting-started) offers three routes:

| Route | What to inspect |
|---|---|
| **Quick Overview**, 2 minutes | Compare CPU, memory and disk in Dashboard. Run Full lifecycle and confirm capacity returns when the simulated instance is deleted. |
| **Technical Demo**, 5–10 minutes | Inspect asynchronous completion, replay, competing reservations, HTTP 503 at the admission limit, worker recovery and liveness during a database fault. Compare the trace with each expected result. |
| **Developer Review**, self-paced | Follow the architecture and source map, check OpenAPI and run the [backend walkthrough](DEMO.md) and [test suites](TESTING.md) in isolation. |

Each of the six scenarios states the problem, modeled behavior and engineering property. Use **Run scenario** or **Next step**, compare **Expected** with **Actual**, and use **Reset** to restore the starting fixture. The operation inspector shows request and response data, operation IDs and state transitions.

## Interpret the data

| Surface | Source |
|---|---|
| Interactive Demo | Seeded synthetic data and browser-modeled requests. The hosted build has no access to the REST backend. |
| Live Console | Real REST responses from the configured backend. The provider simulates instance effects. |
| Performance & Reliability | Historical fixture measurements and separately labeled configured ceilings. |

## Connect Live Console locally

Start the existing ComputeHub backend or establish an authorized loopback forward. From `console/`, use a Bash subshell to supply the bearer through a hidden prompt. The upstream must be an explicit HTTP IP-loopback endpoint. The port in this example denotes the local end of the forward.

```bash
(
  set +x
  read -rsp 'ComputeHub API token: ' COMPUTEHUB_CONSOLE_TOKEN || exit 1
  printf '\n'
  export COMPUTEHUB_CONSOLE_TOKEN
  export COMPUTEHUB_CONSOLE_UPSTREAM=http://127.0.0.1:13000
  npm run dev:live
)
```

Open [Console Dashboard](http://127.0.0.1:5173/#dashboard) and select **Live**. The same-origin gateway adds the bearer on the server. Live starts read-only. Enable writes explicitly in a dedicated test environment. To reconcile or replay an uncertain lifecycle write, retain the exact request and its original key. Node and instance lists reflect the loaded scope. Operation history contains observations and IDs known to the current Console session.

Both local runners bind to `127.0.0.1`. `CONSOLE_PORT` selects another free loopback port. The local Live runner is intended for one operator on a trusted workstation.

## Verify and build

From `console/`:

```sh
npm test
npm run build:local
CONSOLE_BASE=/ComputeHub-Platform/ npm run build:demo
CONSOLE_BASE=/ComputeHub-Platform/ npm run preview:demo
```

Open [the project-subpath preview](http://127.0.0.1:5173/ComputeHub-Platform/). The static artifact is `dist/demo/`. Deploy only this directory to static hosting. Use the final repository subpath for `CONSOLE_BASE` and pass the public GitHub repository URL through `CONSOLE_REPOSITORY_URL` once available. Until it is configured, the landing links to the published container package. The local Live artifact is separate. Start Live using `dev:live` to run its gateway.

[Architecture](ARCHITECTURE.md) · [Engineering case study](CASE-STUDY.md) · [OpenAPI contract](openapi.yaml)

## Console screenshots

[Project overview in English](screenshots/en/portfolio.png) · [Project overview in Russian](screenshots/ru/portfolio.png) · [English operations](screenshots/en/operation-details.png) · [Russian operations](screenshots/ru/operation-details.png)
