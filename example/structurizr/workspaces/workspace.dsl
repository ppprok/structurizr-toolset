workspace {
    model {
        user = person "User" "System user"

        docs = softwareSystem "Architecture Docs Sample" "Sample system to demonstrate C4 views" {
            web = container "Web App" "Serves user interface" "Python"

            api = container "API" "Business logic and orchestration" "Python" {
                auth = component "Auth Component" "Authentication and authorization" "FastAPI dependency"
                usecase = component "Use Case Component" "Coordinates core use-cases" "Python"
            }

            db = container "Database" "Stores domain data" "PostgreSQL" {
                tags "Database"
            }
        }

        user -> web "Uses"
        web -> api "Calls REST API"
        api -> db "Reads/writes"
        usecase -> auth "Checks access"
        usecase -> db "Loads/stores data"

        deployment = deploymentEnvironment "development" {
            deploymentNode "k8s" "Kubernetes" {
                deploymentNode "namespace" "prod" {
                    containerInstance web
                    containerInstance api
                    containerInstance db
                }
            }
        }
    }

    views {
        properties {
            "mermaid.url" "http://localhost:8080/mermaid"
            "mermaid.format" "svg"
            "plantuml.url" "http://localhost:8080/plantuml"
            "plantuml.format" "svg"
        }

        systemLandscape "System_Landscape" "System landscape" {
            include *
            autoLayout lr
        }

        container docs "Container_View" "Container view" {
            include *
            autoLayout lr
        }

        component api "API_Component_View" "Component view for API" {
            include *
            autoLayout lr
        }

        dynamic docs "Sample_Dynamic" "Dynamic view" {
            user -> web "Open app"
            web -> api "Request data"
            api -> db "Load data"
            autoLayout lr
        }

        deployment * development {
            include *
            autoLayout lr
        }

        image docs "Sample_Mermaid" {
            title "Example external mermaid diagram"
            mermaid code-diagrams/sample-mermaid.mmd
        }

        image docs "Sample_Plantuml" {
            title "Example external plantuml diagram"
            plantuml code-diagrams/sample-plantuml.puml
        }

        styles {
            element "Person" {
                shape Person
                background #005f73
                color #ffffff
            }
            element "Software System" {
                background #0a9396
                color #ffffff
            }
            element "Container" {
                background #94d2bd
                color #001219
            }
            element "Component" {
                background #e9d8a6
                color #001219
            }
            element "Database" {
                shape Cylinder
            }

            theme "https://static.structurizr.com/themes/microsoft-azure-2021.01.26/theme.json"
            element "Container" {
                icon images/sample-icon.svg
            }
        }
    }
}