locals {
  selenium = {
    name = "selenium-hub"
    port = 4444
  }
}

resource "kubernetes_deployment" "selenium_hub" {
  metadata {
    name      = local.selenium.name
    namespace = var.label
    labels = {
      app = local.selenium.name
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        app = local.selenium.name
      }
    }

    template {
      metadata {
        labels = {
          app = local.selenium.name
        }
      }

      spec {
        node_selector = {
          node: var.label
        }

        container {
          name  = local.selenium.name
          image = "selenium/hub"
          port {
            container_port = local.selenium.port
          }
          port {
            container_port = 4443
          }
          port {
            container_port = 4442
          }
          liveness_probe {
            http_get {
              path = "/wd/hub/status"
              port = local.selenium.port
            }
            initial_delay_seconds = 30
            timeout_seconds       = 5
          }
          readiness_probe {
            http_get {
              path = "/wd/hub/status"
              port = local.selenium.port
            }
            initial_delay_seconds = 30
            timeout_seconds       = 5
          }
        }
      }
    }
  }

  depends_on = [kubernetes_namespace.dependencies]
}

resource "kubernetes_deployment" "selenium_node_firefox" {
  metadata {
    name      = "selenium-node-firefox"
    namespace = var.label
    labels = {
      app = "selenium-node-firefox"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        app = "selenium-node-firefox"
      }
    }

    template {
      metadata {
        labels = {
          app = "selenium-node-firefox"
        }
      }

      spec {
        node_selector = {
          node: var.label
        }

        volume {
          name = "dshm"
          empty_dir {
            medium = "Memory"
          }
        }

        container {
          name  = "selenium-node-firefox"
          image = "selenium/node-firefox"
          port {
            container_port = 5555
          }
          volume_mount {
            mount_path = "/dev/shm"
            name       = "dshm"
          }
          env {
            name  = "SE_EVENT_BUS_HOST"
            value = local.selenium.name
          }
          env {
            name  = "SE_EVENT_BUS_SUBSCRIBE_PORT"
            value = "4443"
          }
          env {
            name  = "SE_EVENT_BUS_PUBLISH_PORT"
            value = "4442"
          }
        }
      }
    }
  }

  depends_on = [kubernetes_namespace.dependencies]
}

resource "kubernetes_service" "selenium_hub" {
  metadata {
    name      = local.selenium.name
    namespace = var.label
    labels = {
      app = local.selenium.name
    }
  }

  spec {
    selector = {
      app = local.selenium.name
    }

    type = "NodePort"

    session_affinity = "None"

    port {
      port        = local.selenium.port
      target_port = local.selenium.port
      name        = "http"
    }

    port {
      port        = 4443
      target_port = 4443
      name        = "subscribe"
    }

    port {
      port        = 4442
      target_port = 4442
      name        = "publish"
    }
  }

  depends_on = [kubernetes_namespace.dependencies]
}

resource "kubernetes_config_map" "snapshot-script-configmap" {
  metadata {
    name      = "snapshot-script-configmap"
    namespace = var.namespace
  }

  data = {
    "snapshot.py" = <<-EOF
      import os
      import time
      import logging
      from selenium import webdriver
      from selenium.webdriver.common.by import By
      from selenium.webdriver.support import expected_conditions
      from selenium.webdriver.support.ui import WebDriverWait

      logging.basicConfig()
      logging.getLogger().setLevel(logging.INFO)

      def is_element_present(by, selector):
          try:
              driver.find_element(by, selector)
              return True
          except:
              return False

      def safe_get_element(by, identifier):
          while not is_element_present(by, identifier):
              WebDriverWait(driver, 10).until(expected_conditions.presence_of_element_located((by, identifier)))
          return driver.find_element(by, identifier)

      def safe_click(by, identifier, attempts=5):
          # Wait until the element can be clicked, and retry if an animation
          # or overlay still gets in the way of the click.
          for attempt in range(attempts):
              try:
                  WebDriverWait(driver, 30).until(expected_conditions.element_to_be_clickable((by, identifier))).click()
                  return
              except Exception as e:
                  if attempt == attempts - 1:
                      raise
                  logging.info(f"Click on {identifier} failed ({type(e).__name__}), retrying...")
                  time.sleep(2)

      TEST_DURATION = os.environ.get('TEST_DURATION')

      options = webdriver.FirefoxOptions()
      options.add_argument("--headless")
      driver = webdriver.Remote(
        command_executor="http://${local.selenium.name}:${local.selenium.port}/wd/hub",
        options=options
      )

      logging.info("Requesting Grafana page.")
      driver.maximize_window()
      driver.get("http://${helm_release.grafana.name}")

      # Login
      login_form = safe_get_element(By.CLASS_NAME, "login-content-box").find_element(By.TAG_NAME, "form")
      login_form.find_element(By.NAME, "user").send_keys("${local.grafana.username}")
      login_form.find_element(By.NAME, "password").send_keys("${local.grafana.password}")
      login_form.submit()
      logging.info("Logged in successfully.")

      # Wait for the login to finish before leaving the login page
      WebDriverWait(driver, 60).until(lambda d: "/login" not in d.current_url)

      # Open the k6 dashboard directly, with the test's time range in the URL.
      # Clicking through the side menu failed intermittently with
      # ElementNotInteractableException while the menu was still opening.
      driver.get(f"http://${helm_release.grafana.name}/d/k6-test-results?from=now-{TEST_DURATION}m&to=now")
      safe_get_element(By.CLASS_NAME, "scrollbar-view")
      logging.info("Navigated to k6 Test Results Dashboard.")

      # Scroll to the bottom to load entire dashboard
      scroll_body = safe_get_element(By.CLASS_NAME, "scrollbar-view")
      scroll_height = scroll_body.get_property("scrollHeight")
      scroll_top = 0
      while scroll_top < scroll_height:
          # Scroll down by a small increment
          driver.execute_script("arguments[0].scrollTop = arguments[1];", scroll_body, scroll_top)
          # Wait for a short time to simulate scrolling
          time.sleep(0.1)
          # Update the current scroll position
          scroll_top += 10

      # Click on Share button
      safe_click(By.XPATH, "//button[contains(., 'Share')]")
      logging.info("Clicked Share.")

      # Click on Snapshot
      safe_click(By.XPATH, "//button[contains(., 'Snapshot')]")
      logging.info("Selected Snapshot.")

      # Publish on Snapshot
      safe_click(By.XPATH, "//button[contains(., 'Publish to snapshots.raintank.io')]")
      logging.info("Generating raintank URL...")

      # Wait for the URL to be generated (it takes a few seconds)
      time.sleep(5)
      
      # Get the snapshot URL - retry a few times if needed
      snapshot = ""
      for retry in range(10):
          snapshot_input = safe_get_element(By.ID, "snapshot-url-input")
          snapshot = snapshot_input.get_attribute("value")
          if snapshot and "snapshots.raintank.io" in snapshot:
              break
          logging.info(f"Waiting for URL... attempt {retry+1}/10")
          time.sleep(2)
      
      if snapshot:
          logging.info(f"Snapshot URL generated: {snapshot}")
          print(snapshot)
      else:
          logging.error("Failed to get snapshot URL after 10 attempts")
          print("ERROR: No snapshot URL generated")
      
      driver.quit()
    EOF
  }

  depends_on = [kubernetes_namespace.dependencies]
}
