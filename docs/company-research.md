# Progress Partners — company & market read

Background for the DevOps Senior Practical Assessment and the technical review that
follows. Sources: their site (`progresspartners.net`), their public Ashby job board,
LinkedIn JD. Anything marked **(inference)** is my read, not a stated fact — don't
assert it as fact in the review, ask about it instead.

---

## 1. Don't confuse three companies with this name

| Name | What it is |
|---|---|
| **progresspartners.net** | **Yours.** Fully-remote SaaS/mobile product group, Galle hub. |
| progresspartners.com | Boston/NY M&A advisory for adtech & media. Unrelated. |
| Progress Software (PRGS) | Nasdaq-listed enterprise software (OpenEdge, Chef, WhatsUp Gold). Unrelated. |

If you Google them before the call you will land on the wrong two. Also worth knowing
because Progress Software owns **Chef** — if someone mentions "Progress" and Chef in the
same breath, that's a different company.

## 2. What they actually are

- A **portfolio operator**, not a single-product company. They build and scale multiple
  self-serve SaaS and mobile products: "AI tools, productivity and workflow tools,
  collaboration platforms, marketing solutions."
- Scale claim: **millions of monthly users across 160+ countries**; a "100 million+"
  badge appears on the site.
- **Fully remote, no HQ**, "one unified team across time zones." Values language:
  results, transparency, ownership, "a founder's mindset," loyalty to internal talent.
- They say they work with **external development partners** — and they're now hiring
  senior in-house engineers. **(inference)** They're insourcing engineering. Your role is
  part of that shift, which means foundations aren't set yet.

## 3. The job board tells you more than the website

Seven open roles. The shape of the list is the real signal:

| Role | Location | What it leaks |
|---|---|---|
| **DevOps Engineer** | **Galle, SL (hybrid)** | The only infra role, and the only non-remote one |
| Senior Data Engineer | EU remote | "Build the data platform **from scratch**": Airflow, dbt, BigQuery, **AWS + GCP**, Stripe / PayPal / **Solidgate**, GA4, MongoDB, PostgreSQL |
| Senior AI Platform / DevTool Eng | EU remote | Internal AI tooling, RAG, LangChain/LlamaIndex, "secure AI tool usage monitoring" |
| Senior AI Product Engineer | EU remote | Customer-facing AI, eval frameworks |
| Growth PM (Web Funnel & CRO) | EU remote | A/B tests, funnel conversion — growth-led, paid acquisition |
| Senior Voice Support Manager | EU remote | Voice + SMS support run through **BPO** vendors |
| Director – Global Tax | Canada remote | "Multinational SaaS group", transfer pricing, "global subsidiaries" |

**Read it together:** three payment processors, GA4, CRO-obsessed growth, high-volume
consumer support, and a multi-entity corporate structure. That's a **consumer subscription
app business funded by paid acquisition** — not enterprise B2B SaaS. **(inference)**

### What that implies about their infra reality

- **Traffic is spiky and campaign-driven.** Autoscaling and cold-start behaviour matter
  more than steady-state capacity planning.
- **Unit economics are everything.** At millions of low-ARPU users, infra cost per user
  is a business metric. Cost optimisation is listed in the JD's "nice to have" — treat it
  as a core theme instead. You have a real cost-reduction project on your CV; use it.
- **Payments + PII + EU users = GDPR and PCI-DSS scope in real life.** Task 5's
  compliance scenario is not hypothetical for them.
- **Multi-cloud exists** (data platform names AWS *and* GCP) even though your role is
  AWS-only. Don't assume a clean single-account AWS world.
- **(inference)** No mature platform team yet. Data platform "from scratch," internal AI
  tooling being built now, external dev partners historically. The assessment is
  effectively "would we trust this person to set the foundations."

## 4. Why the Galle hub matters

- Only ~a handful of Sri Lanka employees show up in public data — the hub looks new and
  small. **(inference)** You'd be early there, possibly the first or second infra hire.
- Every senior peer is EU-remote. Your working day will be **async-first with an EU
  overlap**, and you'll be the local point of contact for infra. Say you're comfortable
  writing things down — runbooks, ADRs, written handovers — because you will be.
- Hybrid in Galle is unusual for Sri Lankan tech (Colombo dominates). It's a genuine
  differentiator for them in hiring, and a retention story: they're building a real hub,
  not a body shop.

## 5. Market context worth one sentence each

- **Consumer AI tooling is commoditising.** Wrapper products compete on funnel, price and
  retention, not model quality. That's why growth/CRO roles outnumber product roles here.
- **Paid acquisition costs keep rising**, so margin has to come from retention and
  **infra cost per user**. An infra person who talks in cost-per-thousand-requests is
  speaking their language.
- **Regulatory pressure is real for their model**: GDPR for EU users, consent-mode
  requirements on ad platforms, PCI-DSS 4.x obligations on anyone touching card data, and
  app-store subscription/cancellation rules. Compliance work is not optional overhead for
  them.
- **Three PSPs (Stripe, PayPal, Solidgate)** usually means routing around declines and
  chargebacks — i.e. payment reliability is a known pain. Solidgate in particular is
  popular with high-volume EU consumer-subscription businesses.

## 6. Questions to ask in the technical review

Pick two or three. They show you read the business, not just the JD.

1. How many AWS accounts today, and is there an org/landing-zone structure — or is that
   part of what this role builds?
2. Are the products on one shared platform, or does each product carry its own infra?
3. What's driving the infra roadmap right now — cost per user, release velocity, or
   reliability incidents?
4. The data platform is being built on AWS and GCP. Where does that boundary sit for
   infrastructure ownership?
5. Who's on call today, and what does an incident look like when the EU team is asleep?
6. Is there an existing IaC estate to inherit, or is this greenfield after working with
   external dev partners?

## 7. Positioning

You are **not** the greenfield-only candidate and you're not the enterprise-process
candidate. The line that fits this company:

> Seventy-plus environments defined once and provisioned on demand, seven production
> estates on EKS, and a cost programme that took real money out of the bill. I like the
> part where infrastructure stops being something people think about.

Emphasise, in this order: **AWS + Terraform depth → EKS in production → cost
optimisation → observability and incident response → security hardening**. That maps to
their JD and to what a lean, growth-led product group actually feels the pain of.
