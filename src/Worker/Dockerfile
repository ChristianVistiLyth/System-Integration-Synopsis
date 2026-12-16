# Byg med SDK-imaget, og kør med runtime-imaget. Workeren har ikke brug for ASP.NET.
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY Worker.csproj .
RUN dotnet restore
COPY . .
RUN dotnet publish -c Release -o /app --no-restore

FROM mcr.microsoft.com/dotnet/runtime:10.0
WORKDIR /app
COPY --from=build /app .
# Exec-form: dotnet bliver proces 1 i containeren og modtager selv SIGTERM fra Docker.
# Med shell-form ville en shell være proces 1, og workeren ville aldrig få signalet.
ENTRYPOINT ["dotnet", "Worker.dll"]
