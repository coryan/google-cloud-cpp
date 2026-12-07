# Architecture: Compute Library Generation Pipeline

This document explains the architecture and process used to generate C++ client
libraries for Google Compute Engine in `google-cloud-cpp` using the Discovery
Document `compute_public_google_rest_v1.json`.

## Overview

Unlike most Google Cloud services that use gRPC and have official Protobuf
(`.proto`) service definitions, Google Compute Engine is a REST-only service
defined via a Google API Discovery Document.

Because C++ GAPIC client generation in `librarian` operates on Protobuf
definitions, Compute uses a **two-phase generation pipeline** configured
declaratively in [librarian.yaml](../librarian.yaml) and executed entirely by
`librarian`:

```mermaid
graph TD
    subgraph Phase 1: Discovery to Proto
        A[compute_public_google_rest_v1.json] -->|Parse & Analyze| B("librarian generate --discovery-protos compute")
        C["librarian.yaml (cpp.discovery_protos)"] --> B
        B -->|Generate| D["protos/google/cloud/compute/**/*.proto"]
        B -->|Generate| E["google/cloud/compute/**/*_proto_export.h"]
    end
    subgraph Phase 2: Proto to C++
        D -->|Inputs| F("librarian generate compute")
        G["librarian.yaml (cpp.services)"] --> F
        F -->|Generate| H["C++ Client Library google/cloud/compute/.../*.{h,cc}"]
    end
```

______________________________________________________________________

## Phase 1: Discovery to Proto (REST to Proto Translation)

The first phase translates the REST Discovery JSON document into formatted
Protobuf definitions (`.proto` files) and C++ IWYU export headers.

### Key Components

- **Discovery Document**:
  [discovery/compute_public_google_rest_v1.json](discovery/compute_public_google_rest_v1.json)
  Contains all REST schema and resource definitions.
- **Configuration**: [librarian.yaml](../librarian.yaml) Under
  `libraries[name=compute].cpp.discovery_protos`, configures `document_path`,
  `document_url`, `output_path`, `export_output_path`, and `operation_services`.
- **Generation Tool**: `librarian generate --discovery-protos compute` (invoked
  by `ci/cloudbuild/builds/generate-libraries.sh` when
  `UPDATED_DISCOVERY_DOCUMENT=compute` is set).

### Process

1. **Parse JSON & Extract Schemas**: `librarian` parses
   `compute_public_google_rest_v1.json` and extracts its top-level `schemas`
   into a schema graph.
1. **Resource Extraction**: It parses the `resources` section (methods, HTTP
   bindings, path templates, OAuth scopes, and API versions).
1. **Request/Response Synthesis**: In REST, method parameters are mapped to URI
   path segments and query parameters. Protobuf expects a single request
   message, so `librarian` synthesizes a request message for every REST method
   (for example, `GetAddressRequest` grouping `project`, `region`, `address`
   path parameters and query parameters).
1. **Dependency Analysis**: `librarian` traverses the schema dependency graph to
   establish `import` edges between messages and services.
1. **Partitioning and Common Files**: Since Compute has over a thousand types,
   putting them in one file is impractical:
   - Service definitions and synthesized request messages are emitted per
     resource in `protos/google/cloud/compute/<service>/v1/<service>.proto`.
   - Shared schema types are partitioned by resource usage set into sequential
     common files (`protos/google/cloud/compute/v1/internal/common_000.proto`,
     `common_001.proto`, ...).
   - Existing `.proto` files are snapshotted before overwriting so field numbers
     and `reserved` ranges remain wire-compatible across updates.
1. **Writing & Cleanup**:
   - Writes formatted `.proto` files under `protos/google/cloud/compute/` and
     removes any obsolete `v1/internal/common_*.proto` files automatically.
   - Writes C++ export headers (`*_proto_export.h`) under
     `google/cloud/compute/` (for example,
     `google/cloud/compute/addresses/v1/addresses_proto_export.h`). These
     headers contain `IWYU pragma: export` directives targeting the C++ headers
     compiled from `common_xxx.proto`, offering a cleaner public API without
     leaking internal file layout.

______________________________________________________________________

## Phase 2: Proto to C++ (C++ Code Generation)

In this phase, the generated `.proto` files are processed just like regular
protobufs from `googleapis` to generate the C++ client libraries.

### Key Components

- **Generated Protos**: The outputs of Phase 1 under
  `protos/google/cloud/compute/`.
- **Configuration**: [librarian.yaml](../librarian.yaml) Under
  `libraries[name=compute].cpp.services` (and `cpp.http_operation_services`),
  configures each Compute service with `proto_file_source: discovery_document`,
  `generate_rest_transport: true`, and `generate_grpc_transport: false`.
- **Generation Tool**: `librarian generate compute` (or
  `librarian generate --all`).

### Process

1. `librarian` reads the generated `.proto` files from
   `default.cpp.discovery_proto_path` (`protos`).
1. For each configured service (for example, `Addresses`), it generates while
   preserving `*_proto_export.h`:
   - Public client interface (`addresses_client.h`, `addresses_client.cc`).
   - Public connection interface (`addresses_connection.h`,
     `addresses_connection.cc`).
   - Internal stubs and decorators (`internal/addresses_rest_stub.h`,
     `internal/addresses_rest_stub.cc`,
     `internal/addresses_rest_metadata_decorator.cc`, etc.).
   - Mocks (`mocks/mock_addresses_connection.h`).
1. Because `librarian.yaml` configures these services with
   `generate_rest_transport: true` and `generate_grpc_transport: false`,
   `librarian` emits REST-based stubs (`AddressesRestStub` using
   `google::cloud::rest_internal::RestClient`) instead of gRPC stubs.

______________________________________________________________________

## Orchestration: `update_discovery_doc.sh`

The transition between these phases is managed by the shell script
[discovery/update_discovery_doc.sh](discovery/update_discovery_doc.sh).

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant Script as update_discovery_doc.sh
    participant Web as googleapis.com
    participant CB as cloudbuild/build.sh
    participant Config as librarian.yaml
    participant Git as Git Repo

    Dev->>Script: Run script
    Script->>Web: Download latest compute Discovery JSON
    Web-->>Script: Write to compute_public_google_rest_v1.json
    Script->>Git: Commit updated Discovery JSON
    Script->>CB: Run Phase 1: generate-libraries-pr (UPDATED_DISCOVERY_DOCUMENT=compute)
    Note over CB: Runs librarian generate --discovery-protos compute
    CB-->>Script: Write formatted .proto & *_proto_export.h files and remove obsolete common_*.proto

    opt New Compute service protos detected
        Script->>Config: Add service definitions using add_service_to_librarian_yaml
    end

    Script->>CB: Run Phase 2: generate-libraries-pr (without UPDATED_DISCOVERY_DOCUMENT)
    Note over CB: Runs librarian generate --all to emit C++ code from Protos
    CB-->>Script: Write C++ client library code under google/cloud/compute/

    opt New Compute service protos detected
        Script->>Script: Update service_dirs.cmake and service_dirs.bzl with new resource directories
        Script->>Git: Commit updated librarian.yaml and service_dirs files
    end

    Script->>Git: Commit updated generated code
```

When a developer runs this script:

1. It pulls the latest discovery document from the web and commits it.
1. It runs the build system in Cloud Build (`generate-libraries-pr`) with
   `UPDATED_DISCOVERY_DOCUMENT=compute`. This invokes
   `ci/cloudbuild/builds/generate-libraries.sh`, which runs
   `librarian generate --discovery-protos compute` to perform **Phase 1**
   (writing formatted `.proto` files and `*_proto_export.h` headers and removing
   obsolete `common_*.proto` files), then exits early.
1. If new Compute service `.proto` files are detected, it dynamically updates
   `librarian.yaml` to append new service entries to
   `libraries[name=compute].cpp.services`.
1. It runs `generate-libraries-pr` again without `UPDATED_DISCOVERY_DOCUMENT`,
   executing **Phase 2** (`librarian generate --all`) unconditionally so changes
   to existing Compute services as well as any newly added services are
   regenerated.
1. If new Compute service `.proto` files were detected, it inserts the new
   directories into `google/cloud/compute/service_dirs.cmake` and
   `google/cloud/compute/service_dirs.bzl` and commits the `librarian.yaml` and
   `service_dirs.*` updates.
1. It commits all remaining generated code changes (protos, export headers, and
   C++ client sources).
