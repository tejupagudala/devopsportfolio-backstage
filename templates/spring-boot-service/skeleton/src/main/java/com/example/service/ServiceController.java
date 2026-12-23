package com.example.service;

import java.util.Map;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
public class ServiceController {

    @Value("${spring.application.name}")
    private String serviceName;

    @GetMapping("/api/info")
    public Map<String, String> info() {
        return Map.of(
            "service", serviceName,
            "status", "running"
        );
    }
}
