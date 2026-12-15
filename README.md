# Twitch+

Twitch+ is a full-stack app for searching Twitch and recommending streams, videos, and clips. A React UI is served by a Spring Boot API. The API reads live catalog data from the Twitch Helix API, stores accounts and favorites in MySQL, and keeps short-lived Twitch responses in a Caffeine cache.

The public site is https://di6vlhf3sl252.cloudfront.net

## What it does

- Lists top games, and searches streams, videos, and clips for a game.
- Registers an account and signs in with a server session.
- Saves and removes favorites for the signed-in user.
- Recommends content from the games on that user's favorites. Guests, and users with no favorites, see content from the current top games. Items already favorited are left out.
- Caches Twitch responses for one minute.

Favorites are the personalization signal. There is no separate model-training step.

## Run it locally

Install Docker, then from this directory:

```powershell
copy .env.example .env
```

Set `TWITCH_CLIENT_ID` and `TWITCH_CLIENT_SECRET` from your Twitch developer application, and set `DATABASE_PASSWORD`. Then:

```powershell
docker compose up --build
```

Open http://localhost:8080. MySQL stays on the Docker network and is not published to the host. Data is kept in the `mysql-data` volume. Schema creation uses `CREATE TABLE IF NOT EXISTS`, so a later start does not wipe accounts.

To run only MySQL and start the API from the Gradle wrapper instead, use `Backend/twich/docker-compose.yml`. That file publishes MySQL on port 3307. From `Backend/twich`, with the same Twitch variables set:

```powershell
.\gradlew.bat bootRun
```

`HTTP_PROXY_HOST` and `HTTP_PROXY_PORT` are optional. Set them only when this machine must reach Twitch through an HTTP proxy. They are unset on AWS.

## AWS

The service runs on EC2 instance `i-022fca658dee4ab2b` in `us-east-2`, type `t3.micro`. Docker Compose on that instance runs MySQL 8.4 and the Spring Boot app. The Elastic IP is `3.151.157.221`, and the CloudFront origin is `ec2-3-151-157-221.us-east-2.compute.amazonaws.com`. A stop and a later start keep that address. Do not release the Elastic IP. Reboot is safe. Amazon CloudFront terminates HTTPS and forwards viewer cookies, so sign-in sessions work. The instance security group accepts port 8080 from CloudFront only. MySQL is not reachable from the internet.

The live process does not use the local proxy that older builds set to `127.0.0.1:10809`.

Twitch credentials and the database password are environment variables on the instance. They are not stored in this repository. `application.yml` reads `TWITCH_CLIENT_ID` and `TWITCH_CLIENT_SECRET`.

## HTTP API

| Method | Path | Auth | Purpose |
| --- | --- | --- | --- |
| `POST` | `/register` | No | Create an account. JSON body: `username`, `password`, `firstName`, `lastName` |
| `POST` | `/login` | No | Form fields `username` and `password`. Success is HTTP 204 |
| `POST` | `/logout` | Session | End the session. Success is HTTP 204 |
| `GET` | `/game` | No | Top games, or `?game_name=` for a name search |
| `GET` | `/search?game_id=` | No | Streams, videos, and clips for a game |
| `GET` | `/recommendation` | No | Recommendations. A session changes which games are used |
| `GET` | `/favorite` | Session | List favorites |
| `POST` | `/favorite` | Session | Save a favorite. JSON body: `{ "favorite": { ... } }` |
| `DELETE` | `/favorite` | Session | Remove a favorite |

## Layout

| Path | Role |
| --- | --- |
| `twitchfe/` | React source. The UI calls the API on the same origin |
| `Backend/twich/` | Spring Boot API, Twitch client, and the built UI under `src/main/resources/public` |
| `Backend/twich/Dockerfile` | Builds the boot jar and runs it on Java 17 |
| `docker-compose.yml` | MySQL and the API for local use and for the EC2 host |
| `Backend/twich/docker-compose.yml` | MySQL only, for a host-side Gradle run |
