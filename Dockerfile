FROM eclipse-temurin:17.0.8_7-jre
EXPOSE 8443 8080

COPY build/libs/*.jar app.jar
CMD ["java", "-jar", "app.jar"]
