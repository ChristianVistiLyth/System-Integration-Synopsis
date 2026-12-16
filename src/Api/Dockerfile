# Byg med SDK-imaget, og kør med det mindre runtime-image.
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY Api.csproj .
RUN dotnet restore
COPY . .
RUN dotnet publish -c Release -o /app --no-restore

FROM mcr.microsoft.com/dotnet/aspnet:10.0
WORKDIR /app
COPY --from=build /app .
# Exec-form: dotnet bliver proces 1 i containeren og modtager selv SIGTERM fra Docker.
ENTRYPOINT ["dotnet", "Api.dll"]
