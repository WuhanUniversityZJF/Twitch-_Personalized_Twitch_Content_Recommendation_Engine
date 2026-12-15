package com.laioffer.twich;


//import cn.hutool.http.HttpUtil;
import com.laioffer.twich.config.ProxyConfig;
//import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.cache.annotation.EnableCaching;
import org.springframework.cloud.openfeign.EnableFeignClients;
import org.springframework.context.ConfigurableApplicationContext;

//import org.springframework.http.ResponseEntity;
//import org.springframework.web.client.RestTemplate;

@SpringBootApplication
@EnableFeignClients
@EnableCaching  //
public class TwichApplication {



	public static void main(String[] args) {
		String proxyHost = System.getenv("HTTP_PROXY_HOST");
		if (proxyHost != null && !proxyHost.isBlank()) {
			int proxyPort = Integer.parseInt(System.getenv().getOrDefault("HTTP_PROXY_PORT", "10809"));
			ProxyConfig.setGlobalProxy(proxyHost, proxyPort);
		}

		SpringApplication.run(TwichApplication.class, args);
	}
}
