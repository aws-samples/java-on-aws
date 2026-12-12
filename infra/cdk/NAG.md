# cdk-nag notes

## Current versions
- `aws-cdk-lib`: **2.278.0**
- `cdk-nag`: **3.1.0**
- EKS: stable `software.amazon.awscdk.services.eks_v2`

`cdk synth` passes with **0 cdk-nag findings** for all six `template.type`
values (java-on-aws, java-on-amazon-eks, java-performance,
java-spring-ai-agents, java-ai-agents, java-ai-agents-advanced).

## How the checks run

`WorkshopApp` registers the AWS Solutions pack as a CDK policy validation
plugin:

```java
Validations.of(app).addPlugins(new AwsSolutionsChecks(app));
```

The plugin checks every `CfnResource` after synthesis. Any finding that is not
acknowledged, error or warning, fails `cdk synth` (exit code 1). The CLI prints
each finding with its construct path, and the cloud assembly gets
`validation-report.json` (`pluginReports` is empty when there are no
findings). The synthesized templates carry no `cdk_nag` metadata
(`writeSuppressionsToCloudFormation` is off).

## Acknowledging a finding

Use CDK's `Validations.of(construct).acknowledge(...)`. An acknowledgment covers
the construct and everything below it.

- Stack-wide: the list in `WorkshopApp`, applied to `WorkshopStack`.
- One resource: `CodeBuild` acknowledges `AwsSolutions-DDB3` on its
  `PendingBuilds` table.

```java
Validations.of(construct).acknowledge(Acknowledgment.builder()
    .id("AwsSolutions-S1")
    .reason("Why the finding is acceptable")
    .build());
```

Rule ids:

- Base id, for example `AwsSolutions-IAM5`: acknowledges every finding of the
  rule.
- Granular id, for example `AwsSolutions-IAM5[Resource::*]`: acknowledges
  only that finding.
- Use the id without the `AwsSolutions::` prefix that the CLI shows in its
  "Acknowledge with" hint. The prefixed id does not acknowledge the finding.

IAM4 (managed policies, `Policy::...`) and IAM5 (wildcards, `Action::...` and
`Resource::...`) are acknowledged stack-wide by base id, which covers every
template type and generated resource name. Granular IAM ids differ per
template type, so a list of them matches only one template.
