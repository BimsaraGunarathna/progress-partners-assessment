# DevOps Senior Practical Assessment

> Source document as issued by Progress Partners. Verbatim — do not edit.
> Invited 11 Aug 2026 via Ashby (`you.ashbyhq.com/progress-partners/assignment/84e321fe-…`).

## Technical Overview & Context

This assessment evaluates your ability to design, build, and defend production-grade
infrastructure. We are looking for clean code, solid structural organization, and a clear
understanding of architectural trade-offs.

There is no single "correct" architecture. You are expected to make informed engineering
choices regarding cost, security, complexity, and scalability, and be prepared to defend those
choices during your technical review.

## Task 1: Multi-Environment Infrastructure (30 Marks)

**Goal:** Provision a cloud infrastructure foundation using Terraform.

Requirements

- Implement an infrastructure-as-code solution capable of supporting multiple
  environments.
- Design and deploy a networked compute architecture on AWS.
- Implement a state management strategy suitable for a team environment.

## Task 2: Application Containerization (20 Marks)

**Goal:** Containerize the provided sample application.

Requirements

- Deliver a production-ready container image for the application.
- Ensure the container configuration satisfies operational requirements for modern
  orchestrators.

## Task 3: Automated CI/CD Engine (20 Marks)

**Goal:** Implement a deployment pipeline.

Requirements

- Automate the build, verification, and release lifecycle using a CI/CD platform of your
  choice.
- Integrate necessary security controls and deployment safeguards into the workflow.

## Task 4: Observability & Telemetry (20 Marks)

**Goal:** Instrument the infrastructure and application for operational visibility.

Requirements

- Implement a strategy for capturing system metrics, application logs, and actionable
  alerts.

## Task 5: "Architecture" Design & ADR (30 Marks)

**Goal:** Document the architectural evolution of a rapidly scaling platform facing real-world
scaling and compliance limits.

### The Scenario

Your platform is migrating a legacy monolithic application to a microservices architecture
handling an expected 10,000 requests per second. Regulatory compliance dictates that all
Personally Identifiable Information (PII) must be encrypted both at rest and in transit, and
network traffic must strictly adhere to the principle of least privilege.
