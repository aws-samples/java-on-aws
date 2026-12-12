package sample.com;

import io.github.cdklabs.cdknag.AwsSolutionsChecks;
import software.amazon.awscdk.Acknowledgment;
import software.amazon.awscdk.App;
import software.amazon.awscdk.AppProps;
import software.amazon.awscdk.StackProps;
import software.amazon.awscdk.DefaultStackSynthesizer;
import software.amazon.awscdk.DefaultStackSynthesizerProps;
import software.amazon.awscdk.Validations;

import java.util.List;

public class WorkshopApp {
    public static void main(final String[] args) {
        App app = new App(AppProps.builder()
            .analyticsReporting(false)
            .build());

        var workshopStack = new WorkshopStack(app, "WorkshopStack", StackProps.builder()
            .synthesizer(new DefaultStackSynthesizer(DefaultStackSynthesizerProps.builder()
                .generateBootstrapVersionRule(false)
                .build()))
            .build());

        // Add CDK-NAG checks as a CDK policy validation plugin: https://github.com/cdklabs/cdk-nag
        Validations.of(app).addPlugins(new AwsSolutionsChecks(app));

        // Workshop environment acknowledgments - these are acceptable for ephemeral workshop environments
        var acknowledgments = List.of(
            // API Gateway
            ack("AwsSolutions-APIG1", "API Gateway access logging not needed for workshop"),
            ack("AwsSolutions-APIG2", "API Gateway request validation not needed for workshop"),
            ack("AwsSolutions-APIG3", "Workshop API Gateways do not need AWS WAF"),
            ack("AwsSolutions-APIG4", "Workshop environment does not require API Gateway authorization"),
            ack("AwsSolutions-APIG6", "API Gateway access logging not needed for workshop"),
            ack("AwsSolutions-COG4", "Workshop environment does not require Cognito User Pool authorization"),

            // IAM - the base rule id acknowledges every finding of the rule:
            // IAM4 (Policy::<managed policy>) and IAM5 (Action::<action>, Resource::<resource>)
            ack("AwsSolutions-IAM4", "AWS managed policies are acceptable for the ephemeral workshop environment"),
            ack("AwsSolutions-IAM5", "Wildcard permissions are acceptable for the ephemeral workshop environment"),

            // RDS
            ack("AwsSolutions-RDS2", "Workshop non-sensitive test database does not need encryption at rest"),
            ack("AwsSolutions-RDS3", "Workshop environment does not need Multi-AZ to reduce cost"),
            ack("AwsSolutions-RDS6", "Workshop environment uses user/password authentication"),
            ack("AwsSolutions-RDS10", "Workshop environment is ephemeral - database deleted at end"),
            ack("AwsSolutions-RDS11", "Database in private subnet can use default port"),
            ack("AwsSolutions-RDS13", "Workshop database does not need backups"),

            // VPC & Networking
            ack("AwsSolutions-VPC7", "Workshop environment does not need VPC flow logs"),
            ack("AwsSolutions-EC23", "Workshop security groups allow broad access for learning"),

            // Secrets Manager
            ack("AwsSolutions-SMG4", "Ephemeral workshop environment does not need secret rotation"),

            // CloudFront
            ack("AwsSolutions-CFR1", "Workshop environment should be accessible from any geo"),
            ack("AwsSolutions-CFR2", "Ephemeral workshop environment does not need WAF"),
            ack("AwsSolutions-CFR3", "Ephemeral workshop environment does not need logging"),
            ack("AwsSolutions-CFR4", "Workshop IDE uses HTTP origin"),
            ack("AwsSolutions-CFR5", "Workshop IDE uses HTTP origin"),

            // EKS
            ack("AwsSolutions-EKS1", "Workshop EKS cluster uses public access for learning"),
            ack("AwsSolutions-EKS2", "Workshop EKS cluster does not need control plane logging"),

            // EC2 & Auto Scaling
            ack("AwsSolutions-EC28", "Workshop instance does not need detailed monitoring"),
            ack("AwsSolutions-EC29", "Workshop instance does not need termination protection"),

            // CodeBuild
            ack("AwsSolutions-CB4", "CodeBuild uses default AWS-managed CMK for S3"),

            // S3
            ack("AwsSolutions-S1", "Workshop S3 bucket does not need access logs"),

            // Lambda
            ack("AwsSolutions-L1", "Workshop environment uses CDK default Lambda runtimes"),

            // ELB
            ack("AwsSolutions-ELB2", "Workshop environment does not need ALB logs"),

            // ECS
            ack("AwsSolutions-ECS2", "Workshop environment uses temporary containers"),
            ack("AwsSolutions-ECS4", "Workshop environment does not need Container Insights")
        );

        Validations.of(workshopStack).acknowledge(acknowledgments.toArray(Acknowledgment[]::new));

        app.synth();
    }

    private static Acknowledgment ack(String id, String reason) {
        return Acknowledgment.builder().id(id).reason(reason).build();
    }
}