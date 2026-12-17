// CI/CD pipeline mirroring .github/workflows/ci.yml (configure a Multibranch Pipeline or a GitHub webhook).
//
// Agent requirements: Linux, Python 3.11+, Docker CLI with access to a daemon, AWS CLI v2 (publish stage).
// Plugins: Pipeline, JUnit, Credentials Binding, CloudBees AWS Credentials.
//
// Jenkins configuration (placeholders, nothing secret lives in this file):
//   credential  'aws-ecr-push'     AWS credentials for an IAM principal allowed to push to the ECR repo.
//                                  Preferred: run the agent on EC2 with an instance profile instead and
//                                  drop the withCredentials wrapper (no long-lived keys at all).
//   credential  'aws-account-id'   Secret text: the 12-digit AWS account ID.
//   env vars    AWS_REGION, ECR_REPOSITORY (set below; override per controller/folder if needed).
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
                withCredentials([
                    [$class: 'AmazonWebServicesCredentialsBinding', credentialsId: 'aws-ecr-push'],
                    string(credentialsId: 'aws-account-id', variable: 'AWS_ACCOUNT_ID')
                ]) {
                    sh '''
                        REGISTRY="$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
                        aws ecr get-login-password --region "$AWS_REGION" \
                            | docker login --username AWS --password-stdin "$REGISTRY"
                        docker tag "$IMAGE" "$REGISTRY/$ECR_REPOSITORY:$GIT_COMMIT"
                        docker push "$REGISTRY/$ECR_REPOSITORY:$GIT_COMMIT"
                        docker logout "$REGISTRY"
                    '''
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
