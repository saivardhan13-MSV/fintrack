// CI/CD pipeline mirroring .github/workflows/ci.yml (configure a Multibranch Pipeline or a GitHub webhook).
//
// Agent requirements: Linux, Python 3.11+, Docker CLI with access to a daemon, AWS CLI v2 (publish stage).
// Plugins: Pipeline, JUnit, Credentials Binding; CloudBees AWS Credentials only for the key-based fallback.
//
// AWS authentication is independent of GitHub Actions. The GitHub role (fintrack-github-ecr-push)
// trusts only GitHub's OIDC tokens for this repository's main branch, so Jenkins cannot and must not use it.
// Jenkins uses its own IAM principal, with the same push-only ECR policy:
//   default    No configuration: the AWS CLI default credential chain, i.e. the EC2 instance profile
//              of the agent (role e.g. fintrack-jenkins-ecr-push). Short-lived, auto-rotated, no stored keys.
//   fallback   Set AWS_CREDENTIALS_ID to the ID of a Jenkins "AWS Credentials" entry for a dedicated
//              IAM user (e.g. fintrack-jenkins). Long-lived keys: rotate them and prefer the default.
// The account ID is read from STS at run time, so no account-ID credential is needed.
// Nothing secret lives in this file; see docs/ci-cd.md for the IAM setup.
pipeline {
    agent any

    options {
        timeout(time: 30, unit: 'MINUTES')
        disableConcurrentBuilds()
        buildDiscarder(logRotator(numToKeepStr: '20'))
    }

    environment {
        PIP_DISABLE_PIP_VERSION_CHECK = '1'
        PYTHONDONTWRITEBYTECODE = '1'
        AWS_REGION = 'us-east-1'
        ECR_REPOSITORY = 'fintrack'
        AWS_CREDENTIALS_ID = '' // empty = instance profile; set only for the key-based fallback
        IMAGE = "fintrack:${env.GIT_COMMIT}"
        // Tool images pinned to the same versions the GitHub Actions pipeline uses.
        HADOLINT_IMAGE = 'hadolint/hadolint:v2.16.1'
        TRIVY_IMAGE = 'aquasec/trivy:0.77.0'
    }

    stages {
        stage('Install') {
            steps {
                sh '''
                    python3 -m venv .venv
                    .venv/bin/pip install -q -r requirements-dev.txt
                '''
            }
        }

        stage('Lint') {
            steps {
                sh '.venv/bin/ruff check .'
            }
        }

        stage('Type check') {
            steps {
                sh '.venv/bin/mypy fintrack'
            }
        }

        stage('Test') {
            steps {
                sh '''
                    mkdir -p reports
                    .venv/bin/pytest \
                        --junitxml=reports/junit.xml \
                        --cov-report=xml:reports/coverage.xml \
                        --cov-fail-under=90
                '''
            }
        }

        stage('Lint Dockerfile') {
            steps {
                // hadolint picks up .hadolint.yaml from the working directory.
                sh 'docker run --rm -v "$WORKSPACE:/work:ro" -w /work "$HADOLINT_IMAGE" hadolint Dockerfile'
            }
        }

        stage('Build image') {
            steps {
                sh '''
                    docker build \
                        --label org.opencontainers.image.revision="$GIT_COMMIT" \
                        -t "$IMAGE" .
                    docker image inspect "$IMAGE" --format 'Image size: {{.Size}} bytes'
                '''
            }
        }

        stage('Trivy scan') {
            steps {
                sh '''
                    mkdir -p reports
                    TRIVY="docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
                        -v trivy-cache:/root/.cache/ -v $WORKSPACE/reports:/reports $TRIVY_IMAGE"

                    # Full report for the build record; never fails the build.
                    $TRIVY image --no-progress --format json --output /reports/trivy.json "$IMAGE"

                    # Gate: fail only on CRITICAL vulnerabilities that have a fix available.
                    $TRIVY image --no-progress --skip-db-update \
                        --severity CRITICAL --ignore-unfixed --exit-code 1 "$IMAGE"
                '''
            }
        }

        stage('Push to ECR') {
            when { branch 'main' }
            steps {
                script {
                    def push = '''
                        set -eu
                        # Record which principal is pushing (audit trail in the build log).
                        aws sts get-caller-identity --query Arn --output text
                        ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
                        REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
                        # Throwaway Docker config so the registry token never persists on the agent.
                        export DOCKER_CONFIG="$(mktemp -d)"
                        trap 'rm -rf "$DOCKER_CONFIG"' EXIT
                        aws ecr get-login-password --region "$AWS_REGION" \
                            | docker login --username AWS --password-stdin "$REGISTRY"
                        docker tag "$IMAGE" "$REGISTRY/$ECR_REPOSITORY:$GIT_COMMIT"
                        docker push "$REGISTRY/$ECR_REPOSITORY:$GIT_COMMIT"
                    '''
                    if (env.AWS_CREDENTIALS_ID?.trim()) {
                        withCredentials([[$class: 'AmazonWebServicesCredentialsBinding',
                                          credentialsId: env.AWS_CREDENTIALS_ID]]) {
                            sh push
                        }
                    } else {
                        sh push
                    }
                }
            }
        }
    }

    post {
        always {
            junit allowEmptyResults: true, testResults: 'reports/junit.xml'
            archiveArtifacts artifacts: 'reports/**', allowEmptyArchive: true
            sh 'docker image rm -f "$IMAGE" >/dev/null 2>&1 || true'
        }
        failure {
            echo 'Build failed: check the failing stage above (lint, types, tests, Dockerfile lint or Trivy gate).'
        }
    }
}
